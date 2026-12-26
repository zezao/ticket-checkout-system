# Payment Cancel and Refund Saga: Implementation Spec

Status: Draft, on branch `saga-payment-compensation`. Not accepted.

This spec extends `docs/spec/ticket-checkout-system.md`. It works out two rows
of that document's Extensions table, **Provider cancel and operator resolve**
and **Late-success compensation**, as one saga run by the worker. Webhooks,
the fifth fault case in that section, are out of scope.

## Purpose

The main spec releases a seat only after the provider declines. Two cases it
cannot handle:

- **A payment that never resolves.** An attempt still open past `deadline_at`
  keeps its seat held and raises `payments_overdue`. The only way out is the
  hand-written transaction in `docs/runbooks/manual-payment-resolution.md`,
  and that transaction is unsafe with a real provider, because "no charge yet"
  does not prove that none will appear.
- **A success that arrives late.** The mock provider never reverses a decline,
  so `failed` is final. A real provider can succeed after the attempt was
  written off. The customer is then charged for a seat that was released and
  may already belong to someone else.

## Why a saga here and nowhere else

A saga splits one business operation into steps that each commit locally, and
defines a compensating action for each step whose effects must be undone. Two
rules keep it from spreading:

- **The settlement transaction is not split.** Applying one provider result
  still updates the attempt, hold, seat, order and outbox in one transaction,
  as ADR 0003 decides. Splitting it would add intermediate states and failure
  modes without adding anything the saga needs.
- **The saga is orchestrated, not choreographed.** The worker already owns the
  payment state machine, so it also runs the new steps. No service reacts to
  another's events.

The provider is the only external step, so it is the only thing to compensate.

## What the saga does

The operation is **resolve an open payment that is past its deadline**. It has
one forward path and one compensating path.

| Step | Local transaction | Provider call | When it fails |
| --- | --- | --- | --- |
| 1. Record the intent | `created` or `pending` to `cancel_requested` | None | The operator repeats the request |
| 2. Cancel | None | `CancelCharge` | Retry with backoff |
| 3. Apply the answer | Release the seat, or confirm the order | None | Retry; the guard makes a repeat a no-op |
| 4. Watch for a late success | None | `GetCharge` on written-off attempts | Retry on the next interval |
| 5. Record the compensation | `failed` to `refund_required` | None | Retry on the next tick |
| 6. Refund | None | `RefundCharge` | Retry with backoff; an operator may confirm instead |
| 7. Apply the refund | `refund_required` to `refunded` | None | Retry; the guard makes a repeat a no-op |

Step 2 is the external step, and step 6 is its compensation. Steps 2 and 3 use
forward recovery: when the answer is `succeeded`, the attempt is confirmed
instead of compensated. The refund runs only when the success arrives after
the seat was already released.

**Compensation is not a rollback.** A refund does not restore the seat. The
seat may be held or sold to another customer by then, so the hold stays
`payment_failed` and the seat row is not touched. The customer gets the money
back, not the seat.

## Attempt state machine

The hold state machine does not change: it keeps its six states, and a hold
stays `payment_pending` for as long as its attempt is open. Only the attempt
state machine grows.

```text
 created, pending ──(success)───────────────────────────────▶ succeeded
        │                                                       ▲
        │ (decline)                                             │ (cancel answered
        ▼                                                       │  succeeded)
      failed ◀────(cancel answered cancelled or declined)── cancel_requested
        │                                                       ▲
        │ (late success,                                        │ (operator resolve,
        │  inside recheck window)                               │  past deadline_at)
        ▼                                                       │
 refund_required ──(refund)──▶ refunded            created or pending
```

| Current status | Event | Next status |
| --- | --- | --- |
| `created` or `pending` | Operator resolves an attempt past `deadline_at` | `cancel_requested` |
| `cancel_requested` | Cancel answered `cancelled` or `declined` | `failed` |
| `cancel_requested` | Cancel answered `succeeded` | `succeeded` |
| `cancel_requested` | Cancel answered `processing` or `unknown`, or timed out | Unchanged, retry with backoff |
| `failed` | Recheck finds `succeeded`, inside `recheck_until` | `refund_required` |
| `failed` | Recheck finds anything else, inside `recheck_until` | Unchanged, next recheck after the interval |
| `failed` | `recheck_until` has passed | Unchanged, no longer claimed |
| `refund_required` | Refund answered `refunded`, or an operator confirms it | `refunded` |
| `refund_required` | Refund timed out, or answered `unknown` | Unchanged, retry with backoff |
| `refunded` | Any later event | `refunded`, ignored |

Changes to rules in the main spec:

- **Open now includes `cancel_requested`.** `Attempt.Open()` in
  `internal/domain/payment` returns true for `created`, `pending` and
  `cancel_requested`. All three accept `succeeded`, because a worker call
  started before the resolve request may still return `succeeded`.
- **`failed` is no longer final.** It can move to `refund_required`. The final
  statuses are `succeeded` and `refunded`.
- **`CanTransition` and `NextStatus`** learn the new statuses, and the
  table-driven test and the fuzz test in the main spec cover the new pairs.
- **Overdue includes `cancel_requested`.** A cancel that the provider has not
  answered is still an unresolved payment holding a seat, so it counts in
  `payments_overdue`.

## Database changes

Two migrations are needed. PostgreSQL does not allow a new enum value to be
used in the transaction that adds it, and `golang-migrate` may run a migration
inside one transaction. So `0003` adds the values and `0004` uses them.

**`0003_payment_saga.up.sql`** adds values to `payment_status` and extends the
mock provider's table:

```sql
ALTER TYPE payment_status ADD VALUE 'cancel_requested' AFTER 'pending';
ALTER TYPE payment_status ADD VALUE 'refund_required' AFTER 'failed';
ALTER TYPE payment_status ADD VALUE 'refunded' AFTER 'refund_required';

ALTER TABLE mockpay.charges DROP CONSTRAINT charges_status_check;
ALTER TABLE mockpay.charges
    ADD CONSTRAINT charges_status_check
    CHECK (status IN ('succeeded', 'declined', 'processing', 'cancelled'));

ALTER TABLE mockpay.charges ADD COLUMN refunded_at timestamptz;
```

The down migration is a comment that says why it is empty: an enum value
cannot be removed.

**`0004_payment_saga_columns.up.sql`** adds the recheck and refund fields:

```sql
ALTER TABLE payment_attempts
    ADD COLUMN recheck_until        timestamptz,   -- NULL: never rechecked
    ADD COLUMN refunded_at          timestamptz,   -- when the refund was confirmed
    ADD COLUMN refund_confirmed_by  text,          -- 'provider' or an operator id
    ADD CONSTRAINT payment_attempts_refund_check CHECK (
        (status = 'refunded') = (refunded_at IS NOT NULL)
        AND (status = 'refunded') = (refund_confirmed_by IS NOT NULL));

DROP INDEX payments_due_idx;
CREATE INDEX payments_due_idx ON payment_attempts (next_check_at)
    WHERE status IN ('created', 'pending', 'cancel_requested', 'refund_required')
       OR (status = 'failed' AND recheck_until IS NOT NULL);
```

- `recheck_until` is set when an attempt becomes `failed`, to
  `clock_timestamp() + $recheck_window`. It is set for every `failed` attempt,
  whether the provider declined or the cancel released it, because a real
  provider may reverse either one.
- `next_check_at` is reused for the recheck schedule. When an attempt becomes
  `failed`, it is set to `clock_timestamp() + $recheck_interval`, so a
  written-off attempt costs one `GetCharge` per interval and not one per tick.
- Lock order is unchanged. Steps 5 and 7 lock the attempt row and nothing else.

## Provider port and mock provider

`Provider` in `internal/app/ports.go` gains two calls, both idempotent on the
key:

```go
CancelCharge(ctx context.Context, req ChargeRequest) (ChargeResult, error)
RefundCharge(ctx context.Context, req ChargeRequest) (ChargeResult, error)
```

`ChargeStatus` gains `cancelled` and `refunded`. The provider response table
in the main spec gains two rows:

| Provider response | Meaning | May release the seat? |
| --- | --- | --- |
| `cancelled` | The provider holds the key as cancelled and will not accept a charge for it | Yes, after a resolve request |
| `refunded` | A successful charge for the key has been refunded | No; the attempt becomes `refunded` |

**Serialization in the mock.** `CreateCharge` and `CancelCharge` take a row
lock on the charge row before they decide. When the key is unseen,
`CancelCharge` first inserts a `cancelled` row with `ON CONFLICT DO NOTHING`,
so the two calls always meet on the same row. Whichever gets the lock first
decides the outcome for the key.

| Charge row when `CancelCharge` locks it | Answer | Effect on the row |
| --- | --- | --- |
| `cancelled`, including a row it just inserted | `cancelled` | None |
| `declined` | `declined` | None |
| `processing` | `processing` | None |
| `succeeded`, refunded or not | `succeeded` | None |

A later `CreateCharge` for a `cancelled` row answers `cancelled`.

`RefundCharge` locks the row, sets `refunded_at` on a `succeeded` charge and
answers `refunded`. A row with `refunded_at` already set answers `refunded`
again. Any other row answers `unknown`.

**Fault injection.** The mock gains one behavior and one test hook:

- `MOCK_BEHAVIOR=lost_refund_response` records the refund and then returns an
  error, mirroring `timeout_after_charge`.
- `LandCharge(ctx, key, status)` writes a charge for a key. It stands in for
  a request that was still in flight when the cancel answered, and it makes a
  late success deterministic in tests.

## Flow: resolve an overdue payment

**1. Record the intent.** `POST /admin/payments/{id}/resolve` runs:

```sql
BEGIN;
UPDATE payment_attempts
   SET status = 'cancel_requested',
       next_check_at = clock_timestamp(),     -- the next worker tick claims it
       updated_at = clock_timestamp()
 WHERE id = $attempt AND status IN ('created', 'pending')
   AND deadline_at <= clock_timestamp()
RETURNING id;                                 -- zero rows: ROLLBACK, then re-read
COMMIT;
```

The intent is persisted, so the saga survives a worker restart at this point.

**2. Cancel.** The worker claims the attempt and calls `CancelCharge` outside
any transaction.

**3. Apply the answer** in one transaction, locking in the order attempt, hold,
seat:

| Answer | Attempt | Hold | Seat | Also |
| --- | --- | --- | --- | --- |
| `cancelled` or `declined` | `failed` | `payment_failed` | `available` | Outbox `seat.changed`; set `recheck_until` and `next_check_at` |
| `succeeded` | `succeeded` | `confirmed` | `sold` | Insert the order; outbox `seat.changed` and `order.confirmed` |
| `processing`, `unknown`, timeout, 5xx or network error | Unchanged | Unchanged | Unchanged | Store `last_error`; retry with the existing backoff |

The first row is the existing decline transaction with a wider guard. The
second row is the existing success transaction with a wider guard. Neither
writes a new transaction shape.

## Flow: compensate a late success

**4. Watch.** The worker claims `failed` attempts whose `recheck_until` is in
the future and whose `next_check_at` is due, and calls `GetCharge`.

**5. Record the compensation.** A `succeeded` answer moves the attempt:

```sql
UPDATE payment_attempts
   SET status = 'refund_required',
       last_error = 'late_success_after_failed',
       next_check_at = clock_timestamp(),
       updated_at = clock_timestamp()
 WHERE id = $attempt AND status = 'failed'
RETURNING id;                                 -- zero rows: a consistency error
```

No other answer changes the status. The attempt only gets a new
`next_check_at`.

**6. Refund.** The worker claims the attempt and calls `RefundCharge` outside
any transaction.

**7. Apply the refund.** A `refunded` answer, or the operator endpoint below,
runs:

```sql
UPDATE payment_attempts
   SET status = 'refunded',
       refunded_at = clock_timestamp(),
       refund_confirmed_by = $confirmed_by,   -- 'provider' or the operator id
       updated_at = clock_timestamp()
 WHERE id = $attempt AND status = 'refund_required'
RETURNING id;                                 -- zero rows: already refunded
```

## HTTP API

Two admin routes join the router in `internal/adapters/httpapi`. Both are
idempotent and both answer with the attempt, in the same shape as `payment`
in `GET /holds/{id}`.

| Route | Purpose | Success | Errors |
| --- | --- | --- | --- |
| `POST /admin/payments/{id}/resolve` | Start the cancel path | 202 with the attempt | 400 `operator_required`, 404, 409 `payment_not_open`, 409 `payment_not_overdue` |
| `POST /admin/payments/{id}/refunded` | Confirm a refund the worker could not confirm | 200 with the attempt | 400 `operator_required`, 404, 409 `refund_not_required` |

- **Re-read after a lost `resolve`.** If the `UPDATE` matches no rows, read the
  attempt once. `cancel_requested` returns 202. Any other status returns 409
  `payment_not_open` unless the attempt is open and before `deadline_at`,
  which returns 409 `payment_not_overdue`. A missing id returns 404.
- **`X-Operator` identifies, it does not authenticate.** It follows the
  `X-User-ID` convention of the main spec. The deployment must not route the
  admin paths to the public internet until an authenticating proxy or a
  signed-header check sits in front of them.
- **Customer-facing routes are unchanged.** `POST /holds/{id}/payment` returns
  202 while the attempt is `created`, `pending` or `cancel_requested`, and 200
  once it is `succeeded`, `failed`, `refund_required` or `refunded`. Customers
  cannot cancel a payment.

## Worker changes

`Settlement.Settle` in `internal/app/settlement.go` picks the provider call
from the attempt status:

| Attempt status | Provider call |
| --- | --- |
| `created` | `CreateCharge` |
| `pending` | `GetCharge`, then `CreateCharge` on `unknown` |
| `cancel_requested` | `CancelCharge` |
| `refund_required` | `RefundCharge` |
| `failed`, inside the recheck window | `GetCharge` |

- `ClaimDue` uses the status list of the widened index.
- `ApplyResult` gains the outcomes `cancelled`, `refunded` and `recheck`.
- `payments_overdue` counts `cancel_requested` attempts as well.
- Two counters join `/metrics`: `payment_cancels_total{result}` and
  `payment_refunds_total{result}`. The gauge `payments_refund_required`
  counts attempts in `refund_required` and raises an alert when it is above
  zero.

Two settings join the worker configuration:

| Setting | Default | Meaning |
| --- | --- | --- |
| `PAYMENT_RECHECK_INTERVAL` | `1h` | Wait between two rechecks of a written-off attempt |
| `PAYMENT_RECHECK_WINDOW` | `24h` | How long a written-off attempt is rechecked |

## Invariants

Invariants 1 to 10 in the main spec stay. Invariant 8 is reworded, and three
are added. Name each test after its row.

| # | Invariant | Enforced by | Test |
| --- | --- | --- | --- |
| 8 | An ambiguous payment never releases a seat | Only a provider `declined` or `cancelled` answer releases a seat, never a timeout | Unchanged: a timeout after the charge keeps the seat held |
| 11 | A charged customer gets an order or a refund | Every `failed` attempt is rechecked; a late `succeeded` moves it to `refund_required` and then `refunded` | A success that lands after the release ends in `refunded` |
| 12 | Compensation never touches a seat | Steps 5 and 7 update only the attempt row | A late success on a seat that another user now holds leaves that hold unchanged and creates no order |
| 13 | A cancel is durable at the provider | `CreateCharge` and `CancelCharge` serialize on the charge row; a `cancelled` row rejects a later create | A cancel racing a create ends in exactly one of `succeeded` and `cancelled`, never both |

The invariant checker in `internal/adapters/postgres/invariants.go` gains one
query: an attempt in `refund_required` or `refunded` whose hold is not
`payment_failed`.

## Testing and acceptance

The fault cases are the ones the main spec asks for, minus webhooks. All run
against the real migrations through Testcontainers, like the existing suite.

| Case | Setup | Expected |
| --- | --- | --- |
| Delayed success after write-off | Resolve an overdue attempt, call `LandCharge` with `succeeded` after the cancel | The attempt reaches `refund_required`, then `refunded`; the seat and the hold do not change |
| Cancel racing a create | Run `CreateCharge` and `CancelCharge` on one key concurrently, 50 rounds | Each round ends in one outcome; a key that answered `cancelled` never answers `succeeded` |
| Lost refund response | `MOCK_BEHAVIOR=lost_refund_response`, then the operator endpoint | The worker leaves the attempt in `refund_required`; the endpoint moves it to `refunded` with `refund_confirmed_by` set to the operator |
| Restart at each step | Kill the worker after each of the seven steps | After restart the attempt converges without operator input, except after step 6 with a lost response |
| Resolve guards | Repeat the request; resolve before `deadline_at`; omit `X-Operator` | 202 with the same attempt; 409 `payment_not_overdue`; 400 `operator_required` |
| Refund guards | Repeat the request; call it on a `failed` attempt | 200 with the same attempt; 409 `refund_not_required` |
| Decline stays decline | `MOCK_BEHAVIOR=decline`, wait past the recheck interval | The recheck finds `declined` and the attempt stays `failed` |

The existing payment tests must pass unchanged, because the hold state
machine and the settlement transaction are the same.

## What stays out of scope

- Webhooks and their duplicate and out-of-order delivery.
- Customer-initiated cancel.
- A refund that runs before the cancel answered, with the seat still held.
- A real provider adapter.
- Splitting the settlement transaction across contexts.

## Implementation order

Each step builds and passes `make test` before the next one starts.

1. Migrations `0003` and `0004`, the new statuses in `internal/domain/payment`,
   and the transition tests.
2. The provider port, the mock's `CancelCharge`, `RefundCharge`, row locking,
   `lost_refund_response` and `LandCharge`.
3. The settlement use case and the worker loop.
4. The store transactions and the invariant checker query.
5. The admin routes.
6. The integration tests for invariants 11 to 13 and the fault cases.
7. Docs: move the two rows out of Extensions in the main spec, write ADR 0005,
   update `README.md` and `docs/testing.md`, and rewrite the runbook around the
   resolve route.

## Open questions

- **Recheck window.** A provider can succeed later than 24 hours after the
  cancel. Should the window be longer, or should a provider reconciliation
  report cover what comes after it?
- **Customer notification.** Should step 5 and step 7 write a
  `payment.refunded` outbox row, even though nothing consumes it yet?
- **Automatic refund.** Step 6 refunds without a person. Is that acceptable for
  study and for a real provider, or should the first refund be an operator
  action?
- **Admin authentication.** Is an identifying header enough for this branch, or
  should the admin routes require a signed header from the start?
