#!/usr/bin/env bash
# Smoke test for the deployed stack: signs in through Cognito, calls the API
# through API Gateway, holds a seat, pays, and waits for confirmation.
#
# Environment overrides: AWS_PROFILE (ticket), AWS_REGION (us-east-1),
# API_URL, COGNITO_USER_POOL_ID, COGNITO_CLIENT_ID, SMOKE_USERNAME,
# SMOKE_PASSWORD.

set -euo pipefail

if [ -n "${AWS_PROFILE:-}" ] || [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
  export AWS_PROFILE="${AWS_PROFILE:-ticket}"
fi
AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION

if [ -n "${AWS_PROFILE:-}" ]; then
  AWS=(aws --profile "$AWS_PROFILE" --region "$AWS_REGION" --cli-connect-timeout 1)
else
  AWS=(aws --region "$AWS_REGION" --cli-connect-timeout 1)
fi

die() {
  echo "smoke: $*" >&2
  exit 1
}

API_URL="${API_URL:-$("${AWS[@]}" apigatewayv2 get-apis \
  --query 'Items[?Name==`ticket-checkout-api`].ApiEndpoint | [0]' --output text)}"
[ -n "$API_URL" ] && [ "$API_URL" != "None" ] || die "could not discover ticket-checkout-api"
API_URL="${API_URL%/}"

POOL_ID="${COGNITO_USER_POOL_ID:-$("${AWS[@]}" cognito-idp list-user-pools \
  --max-results 20 --query 'UserPools[0].Id' --output text)}"
[ -n "$POOL_ID" ] && [ "$POOL_ID" != "None" ] || die "could not discover a Cognito user pool"

CLIENT_ID="${COGNITO_CLIENT_ID:-$("${AWS[@]}" cognito-idp list-user-pool-clients \
  --user-pool-id "$POOL_ID" --query 'UserPoolClients[0].ClientId' --output text)}"
[ -n "$CLIENT_ID" ] && [ "$CLIENT_ID" != "None" ] || die "could not discover the Cognito app client"

USERNAME="${SMOKE_USERNAME:-smoke@example.com}"
if [ -z "${SMOKE_PASSWORD:-}" ]; then
  SMOKE_PASSWORD=$("${AWS[@]}" secretsmanager get-secret-value \
    --secret-id ticket-checkout/smoke-password --query SecretString --output text)
fi

TOKEN=$("${AWS[@]}" cognito-idp initiate-auth --client-id "$CLIENT_ID" \
  --auth-flow USER_PASSWORD_AUTH \
  --auth-parameters "USERNAME=$USERNAME,PASSWORD=$SMOKE_PASSWORD" \
  --query AuthenticationResult.IdToken --output text)
[ -n "$TOKEN" ] && [ "$TOKEN" != "None" ] || die "Cognito sign-in returned no ID token"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BODY="$TMP/body"

call() {
  local expected="$1"
  shift
  local status
  status=$(curl -4 -sS -o "$BODY" -w '%{http_code}' "$@") || die "curl failed for $*"
  if [ "$status" != "$expected" ]; then
    echo "response: $(cat "$BODY")" >&2
    die "expected HTTP $expected, got $status for $*"
  fi
}

AUTH=(-H "Authorization: Bearer $TOKEN")

echo "1. health and readiness"
call 200 "$API_URL/healthz"
call 200 "$API_URL/readyz"

echo "2. unauthenticated request is rejected"
call 401 "$API_URL/events"

echo "3. list events with the Cognito token"
call 200 "${AUTH[@]}" "$API_URL/events"
EVENT_ID=$(python3 -c 'import json,sys; e=json.load(open(sys.argv[1])).get("events") or []; print(e[0]["id"] if e else "")' "$BODY")
[ -n "$EVENT_ID" ] || die "no events returned; run the seed task (ticket-checkout-seed) on a demo stack"
echo "   event=$EVENT_ID"

echo "4. list seats"
call 200 "${AUTH[@]}" "$API_URL/events/$EVENT_ID/seats"
SEAT_ID=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); a=[s["id"] for s in d["seats"] if s["status"]=="available"]; print(a[0] if a else "")' "$BODY")
[ -n "$SEAT_ID" ] || die "no available seat found; re-run the seed task if this is a fresh stack"
echo "   seat=$SEAT_ID"

echo "5. create hold (client-supplied X-User-ID is overwritten by the gateway)"
call 201 "${AUTH[@]}" \
  -H "Content-Type: application/json" \
  -H "X-User-ID: 00000000-0000-0000-0000-000000000000" \
  -X POST -d "{\"seat_id\":\"$SEAT_ID\"}" \
  "$API_URL/events/$EVENT_ID/holds"
HOLD_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["hold"]["id"])' "$BODY")
echo "   hold=$HOLD_ID"

echo "6. start payment"
KEY="smoke-$(date +%s)-$RANDOM"
call 202 "${AUTH[@]}" -H "Idempotency-Key: $KEY" -X POST "$API_URL/holds/$HOLD_ID/payment"

echo "7. poll until the worker settles"
STATUS=""
for _ in $(seq 1 30); do
  call 200 "${AUTH[@]}" "$API_URL/holds/$HOLD_ID"
  STATUS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["hold"]["status"])' "$BODY")
  case "$STATUS" in
    confirmed | payment_failed | released | expired) break ;;
  esac
  sleep 1
done
[ "$STATUS" = "confirmed" ] || {
  cat "$BODY" >&2
  die "hold ended in status $STATUS"
}
python3 -c 'import json,sys; print("   confirmed:", json.dumps(json.load(open(sys.argv[1]))))' "$BODY"
echo "smoke test passed"
