# Deploying to AWS

Phase 6 provisions the stack with Terraform and deploys it from GitHub Actions.
`docs/deploy/console-walkthrough.md` records the manual console pass used to
learn the resources; this directory is the repeatable path.

## Target stack (region `us-east-1`)

- ECS Fargate service `ticket-checkout-api` behind an internal ALB, and
  `ticket-checkout-worker` with no inbound ingress, both from one ECR image on
  ARM64 (Graviton) Fargate tasks.
- API Gateway HTTP API with a Cognito user pool JWT authorizer and a VPC link
  to the internal ALB. The gateway overwrites `X-User-ID` with the verified
  `sub` claim, so the Go handlers never trust a client header.
- RDS PostgreSQL 17 (`db.t4g.micro`, single-AZ) and ElastiCache Redis 7.1
  (`cache.t4g.micro`, single node), both in private subnets.
- Fargate tasks run in public subnets with public IPs for outbound access to
  ECR, Secrets Manager and CloudWatch Logs; there is no NAT gateway.
- Secrets Manager holds the database URL, Redis URL and smoke-test password.
- One-off ECS tasks run database migrations (and the optional demo seed) from
  the same application image.

Fixed desired counts (1 api, 1 worker) are intentional; v1 has no autoscaling.

## One-time bootstrap

The Terraform state bucket and the GitHub Actions OIDC role must exist before
the first CI deploy:

```sh
./deploy/bootstrap.sh
```

This creates (idempotently):

- S3 bucket `ticket-checkout-tfstate-<account-id>` with versioning, SSE-S3,
  public access blocked, and S3-native state locking (`use_lockfile = true`).
- IAM OIDC provider for `token.actions.githubusercontent.com` if missing.
- IAM role `ticket-checkout-github-deploy` that only the GitHub repository
  `zezao/ticket-checkout-system` on `refs/heads/main` can assume. It carries
  `AdministratorAccess` so Terraform can manage every service in this stack;
  narrow it in a real production account.

Then add the repository variable in GitHub (**Settings → Secrets and variables
→ Actions → Variables**):

- `AWS_ROLE_ARN` = `arn:aws:iam::<account-id>:role/ticket-checkout-github-deploy`
- Optional: `SEED_DATA=false` to skip the demo seed task on deploys.

## GitHub Actions deployment

`.github/workflows/deploy.yml` is manual-only: start it from **Actions →
Deploy → Run workflow** (it deploys the selected commit on `main`). CI still
runs automatically on every push and pull request; only deployment is manual.

1. **test** — `golangci-lint run` and `go test -race ./...` (including the
   Testcontainers integration suites). A red build stops the pipeline.
2. **deploy** (OIDC, no long-lived AWS keys):
   - initializes Terraform with the S3 backend;
   - creates the ECR repository if needed;
   - builds the ARM64 image and pushes it tagged with the commit SHA;
   - runs `terraform apply` with that image tag;
   - runs the migration ECS task and, unless `SEED_DATA=false`, the seed task;
   - forces a new deployment of both services and waits until stable;
   - runs `./deploy/smoke.sh` through API Gateway with a Cognito token: lists
     events/seats, creates a hold with a bogus `X-User-ID` (proving the
     gateway overwrites it), starts payment and polls until the worker confirms.

## Destroy

Destroy everything the stack created from GitHub Actions:
**Actions → Destroy → Run workflow**, type `destroy` and run. This invokes
`terraform destroy` with the same role and S3 state.

Local equivalent:

```sh
make tf-destroy
```

`terraform destroy` removes the VPC, RDS, ElastiCache, ECS, ALB, API Gateway,
Cognito, ECR repository, log groups, secrets and IAM roles. ECS task
definitions are deregistered (AWS keeps inactive revisions). The bootstrap
resources (state bucket, OIDC provider and `ticket-checkout-github-deploy`
role) remain so the stack can be re-applied later; they cost essentially
nothing and are removed separately if you retire the project.

The stack bills hourly while it exists (ALB, RDS, ElastiCache, two Fargate
tasks, public IPv4s — roughly a few dollars per day in `us-east-1`). Destroy
between demos.

## Local Terraform workflow

```sh
./deploy/bootstrap.sh          # once
make tf-init                   # S3 backend, bucket derived from account id
make tf-apply IMAGE_TAG=local  # or terraform plan first with make tf-plan
```

A fresh apply needs the image in ECR before ECS services start. The GitHub
Actions pipeline handles this with a targeted apply of the ECR repository,
then the image push, then the full apply. For a local from-scratch deploy,
apply the ECR repository first:

```sh
terraform -chdir=deploy/terraform apply -auto-approve \
  -target=aws_ecr_repository.app -target=aws_ecr_lifecycle_policy.app
# build and push the image (see the console walkthrough Stage 4)
make tf-apply IMAGE_TAG=local
./deploy/run-ecs-task.sh ticket-checkout-migrate
./deploy/run-ecs-task.sh ticket-checkout-seed   # optional demo data
./deploy/smoke.sh
```

`deploy/run-ecs-task.sh` discovers the public subnets and migrate security
group by tag, runs the task, waits for it to stop, and prints CloudWatch logs
on failure.
