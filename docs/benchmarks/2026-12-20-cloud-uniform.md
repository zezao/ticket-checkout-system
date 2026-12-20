# Cloud uniform benchmark, 2026-12-20

First benchmark run against the Terraform-deployed AWS stack (deployed by the
GitHub Actions pipeline at commit `cc0a704`).

## Setup

| Component | Setting |
| --- | --- |
| Region | `us-east-1` |
| API / worker | ECS Fargate, ARM64, 0.25 vCPU / 0.5 GiB each |
| Database | RDS PostgreSQL 17.12, `db.t4g.micro`, single-AZ, gp2 20 GiB |
| Cache | ElastiCache Redis OSS 7.1, `cache.t4g.micro`, single node, TLS |
| Ingress | API Gateway HTTP API + Cognito JWT authorizer → VPC link → internal ALB → api |
| Load generator | k6 2.4.0 on a one-off ECS Fargate task (x86_64, 0.5 vCPU / 1 GiB) in the same VPC, calling the internal ALB directly with `X-User-ID` headers like the local harness (API Gateway/Cognito bypassed) |
| Benchmark data | `bench/bench_seed.sql` (event with 1,000 seats), applied by a one-off `postgres:17-alpine` ECS task |
| Scenario | `uniform`, 50 VUs, 30s |

Image for k6 was built from `bench/Dockerfile` and pushed to the stack's ECR
repository under the `bench` tag.

## Results

From `raw/cloud-uniform-20261220T030714Z/k6.txt`:

- 9,188 iterations in 30.1s — **305.26 iterations/s**
- 18,193 HTTP requests — **604.44 req/s**
- `hold_success`: 9,004; `hold_conflict` (409, expected): 184; unexpected errors: **0**
- `http_req_failed`: **0.00%**
- `hold_duration`: p50 **99.71 ms**, p90 136.45 ms, p95 **169.89 ms**, p99 **240.95 ms**, max 697.02 ms
- `release_duration`: p50 71.46 ms, p95 90.35 ms, p99 146.98 ms
- `iteration_duration`: p50 172.49 ms, p95 228.65 ms, p99 391.96 ms

## Caveats

- The load generator targeted the internal ALB directly, so these numbers
  measure the Go API + PostgreSQL + Redis path, not API Gateway/Cognito
  overhead.
- Pool utilization, outbox lag and PostgreSQL CPU were not sampled: the API
  and worker metrics endpoints are internal-only in this deployment.
- One 30s run, no pass/fail thresholds, matching the local benchmark protocol.
  Absolute numbers are specific to the instance sizes above.
