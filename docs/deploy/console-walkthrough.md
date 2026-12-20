# Console walkthrough: first deployment to AWS

This walkthrough takes a clean AWS account to the Phase 6 target stack using
the AWS Management Console for the deployment, then tears it down with one
command. It is the learning pass; the Terraform stack under `deploy/terraform/`
is the repeatable path.

- Region: `us-east-1` (cheapest region that supports every service used here)
- Console prefix: `ticket-checkout-`
- Tag every taggable resource with `Project=ticket-checkout`

Keep a scratch file with the resource ids and endpoints you collect in each
stage. You will need them in later stages and for the smoke test.

## Stage 0: Account and CLI access

All console work in this stage happens in **us-east-1** (pick it in the top
right of the console before starting).

### 1. Protect the root user

1. Sign in to the AWS Console as the root user (the email you signed up with).
2. Open the account menu and go to **Security credentials**.
3. Under **Multi-factor authentication (MFA)**, assign an MFA device to root.
4. Do not create root access keys.

### 2. Set a budget alert

1. Open **Billing and Cost Management** -> **Budgets**.
2. Create a zero-spend or monthly cost budget with an email alert (for example
   USD 25). The stack bills by the hour while it runs, so this is a safety net.

### 3. Enable IAM Identity Center

1. Open **IAM Identity Center** in `us-east-1`.
2. Choose **Enable**. If asked, enable it with AWS Organizations (the console
   creates the organization for this standalone account).
3. Confirm the **Region** shown is `us-east-1`. This cannot be changed later.
4. Leave the identity source as the Identity Center directory.

Record from the IAM Identity Center dashboard:

- **AWS access portal URL**: `https://d-xxxxxxxxxx.awsapps.com/start`
- **Account ID**: the 12-digit account number

### 4. Create an admin user and permission set

1. **Users** -> **Create user**:
   - Username: `ze-admin`
   - Email: your email
   - Password: choose **Set a password** and store it somewhere safe.
2. **Permission sets** -> **Create permission set**:
   - Predefined permission set: `AdministratorAccess`
   - Name: `TicketAdmin`
   - Session duration: 4 hours (enough for a console session; raise it if you
     prefer fewer sign-ins)
3. **AWS accounts** -> select your account -> **Assign users**:
   - User: `ze-admin`
   - Permission set: `TicketAdmin`

### 5. Configure the CLI with SSO

Run this yourself in the repository directory. Answers to the prompts:

```sh
aws configure sso --profile ticket
```

| Prompt | Answer |
| --- | --- |
| SSO session name | `ticket` |
| SSO start URL | the AWS access portal URL from step 3 |
| SSO region | `us-east-1` |
| SSO registration scopes | default (`sso:account:access`) |
| Account | the account shown for your email |
| Role | `TicketAdmin` |
| Default region | `us-east-1` |
| Default output format | `json` |
| Profile name | `ticket` |

A browser opens for SSO sign-in. Sign in as `ze-admin`, change the password if
prompted, register an MFA device, and allow access for the CLI.

Verify the session:

```sh
aws sso login --profile ticket
aws sts get-caller-identity --profile ticket
```

The ARN should look like
`arn:aws:sts::<account-id>:assumed-role/AWSReservedSSO_TicketAdmin_.../ze-admin`.
Use `--profile ticket --region us-east-1` on every AWS CLI command in this
walkthrough (or run `export AWS_PROFILE=ticket` in your shell).

## Stage 1: Network and security groups

All work in **VPC** in `us-east-1`.

### 1. Create the VPC with the wizard

1. **VPC** -> **Create VPC** -> choose **VPC and more**.
2. Set:
   - **Name tag auto-generation**: `ticket-checkout` (Custom)
   - **IPv4 CIDR block**: `10.20.0.0/16`
   - **IPv6 CIDR block**: no IPv6 CIDR block
   - **Tenancy**: Default
   - **Number of Availability Zones (AZs)**: 2, picking `us-east-1a` and `us-east-1b`
   - **Number of public subnets**: 2
   - **Number of private subnets**: 2
   - **NAT gateways**: **None** (this is the cost trap we are avoiding)
   - **VPC endpoints**: **None**
   - **DNS options**: enable DNS hostnames and DNS resolution
3. Create the VPC and wait until its state is **Available**.

The wizard creates the internet gateway, public route table (with `0.0.0.0/0`
to the internet gateway) and per-AZ private route tables (local route only).

4. Add the project tag to the VPC: select `ticket-checkout-vpc` -> **Tags** ->
   **Manage tags** -> add `Project=ticket-checkout`.

Record: VPC id, the two public subnet ids, the two private subnet ids.

### 2. Create the security groups

Create these in **EC2 -> Security groups -> Create security group**, all in
`ticket-checkout-vpc`, each with the tag `Project=ticket-checkout`. Leave the
default outbound rules in place.

| Security group | Inbound rules |
| --- | --- |
| `ticket-checkout-vpclink-sg` | none |
| `ticket-checkout-alb-sg` | HTTP (TCP 80) from `ticket-checkout-vpclink-sg` |
| `ticket-checkout-api-sg` | Custom TCP 8080 from `ticket-checkout-alb-sg` |
| `ticket-checkout-worker-sg` | none |
| `ticket-checkout-migrate-sg` | none |
| `ticket-checkout-db-sg` | PostgreSQL (TCP 5432) from `ticket-checkout-api-sg`, `ticket-checkout-worker-sg`, `ticket-checkout-migrate-sg` |
| `ticket-checkout-redis-sg` | Custom TCP 6379 from `ticket-checkout-api-sg`, `ticket-checkout-worker-sg` |

Create them in the order listed; each rule that references another security
group needs that group to exist first. In the console source field, pick
**Security group** and select the referenced group by name.

The worker and migrate groups have no inbound rules: worker has no ingress, and
one-off migrate tasks only need egress.

## Stage 2: RDS PostgreSQL

Work in **RDS** in `us-east-1`.

### 1. Create the DB subnet group

1. **Subnet groups** -> **Create DB subnet group**.
   - Name: `ticket-checkout-db-subnets`
   - Description: `Private subnets for ticket-checkout PostgreSQL`
   - VPC: `ticket-checkout-vpc`
   - Availability zones: `us-east-1a` -> `ticket-checkout-subnet-private1-us-east-1a`,
     `us-east-1b` -> `ticket-checkout-subnet-private2-us-east-1b`
2. Create the group.

### 2. Create the database

1. **Databases** -> **Create database** -> **Standard create**.
2. **Engine options**: PostgreSQL, engine version **PostgreSQL 17** (latest 17.x).
3. **Templates**: Free tier (then confirm the settings below; adjust anything
   the template locked in).
4. **Settings**:
   - DB instance identifier: `ticket-checkout-db`
   - Credentials management: **Self managed**
   - Master username: `tickets_admin`
   - Master password: generate a 24-character alphanumeric password and store
     it safely (`LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24; echo`).
     Keep it URL-safe: alphanumeric only.
5. **Instance configuration**: Burstable classes, `db.t4g.micro`.
6. **Storage**: 20 GiB, gp3 if offered, storage autoscaling **off**.
7. **Availability & durability**: **Single-AZ** (Multi-AZ off).
8. **Connectivity**:
   - Compute resource: **Don't connect to an EC2 compute resource**
   - Network type: IPv4
   - VPC: `ticket-checkout-vpc`
   - DB subnet group: `ticket-checkout-db-subnets`
   - Public access: **No**
   - VPC security group: **Choose existing** -> `ticket-checkout-db-sg`
     (remove the default group)
   - Availability zone: No preference
9. **Additional configuration**:
   - Initial database name: `tickets` (must set this; otherwise no database is created)
   - DB parameter group: default
   - Backup retention: 1 day
   - Encryption: default AWS managed key
   - Deletion protection: **off** (easy teardown; do not expose this setup in production)
   - Performance Insights, Enhanced Monitoring and log exports: off
   - Auto minor version upgrade: off
10. Add the `Project=ticket-checkout` tag and create the database. Wait for
    status **Available** (several minutes).

Record the **endpoint** (for example
`ticket-checkout-db.xxxxx.us-east-1.rds.amazonaws.com`) and port `5432`.

### 3. Store the database URL in Secrets Manager

In **Secrets Manager** -> **Store a new secret**:

- Secret type: **Other type of secret** -> **Plaintext** tab
- Value:
  `postgres://tickets_admin:<password>@<rds-endpoint>:5432/tickets?sslmode=require`
- Secret name: `ticket-checkout/database-url`
- Tag: `Project=ticket-checkout`
- Automatic rotation: off
- Encryption key: default `aws/secretsmanager`

## Stage 3: ElastiCache Redis

Work in **ElastiCache** in `us-east-1`.

### 1. Create the cache subnet group

**Subnet groups** -> **Create subnet group**:

- Name: `ticket-checkout-redis-subnets`
- Description: `Private subnets for ticket-checkout Redis`
- VPC: `ticket-checkout-vpc`
- Select **only the private subnets**:
  `ticket-checkout-subnet-private1-us-east-1a` and
  `ticket-checkout-subnet-private2-us-east-1b`

### 2. Create the cache

**Redis OSS caches** -> **Create** (configure it yourself, not a serverless
cache):

- Name: `ticket-checkout-redis`
- Engine: **Redis OSS**, version **7.1** (latest 7.x)
- Deployment: node-based, **cluster mode disabled**, **1 node** (0 replicas),
  Multi-AZ off
- Node type: `cache.t4g.micro`
- Subnet group: `ticket-checkout-redis-subnets`
- Security group: `ticket-checkout-redis-sg` (remove any default group)
- Encryption at rest: enabled (AWS managed key)
- Encryption in transit: enabled (TLS)
- Auth token: set a 32-character alphanumeric token and save it
  (`LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32; echo`)
- Automatic backups: off / retention 0
- Deletion protection: off
- Tag: `Project=ticket-checkout`

Create the cache and wait for status **Available** (several minutes). Record
the **primary endpoint** (host and port 6379).

### 3. Store the Redis URL in Secrets Manager

Create `ticket-checkout/redis-url` with **Other type of secret** ->
**Plaintext**:

`rediss://:<auth-token>@<primary-endpoint>:6379/0`

Note the `rediss://` scheme (TLS) and the colon before the token (empty
username). Tag `Project=ticket-checkout`, rotation off.

## Stage 4: ECR and the application image

Work in **ECR** in `us-east-1`.

### 1. Create the repository

**Repositories** -> **Create repository**:

- Visibility: **Private**
- Repository name: `ticket-checkout`
- Tag immutability: mutable
- Scan on push: on
- Encryption: default (AES-256)
- Tag: `Project=ticket-checkout`

### 2. Build and push the image

From the repository root, using the same image for api, worker, migrate and
seed:

```sh
export AWS_PROFILE=ticket
export AWS_REGION=us-east-1
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"

aws ecr get-login-password --region "$AWS_REGION" | \
  docker login --username AWS --password-stdin "$REGISTRY"

docker build --platform linux/arm64 -t ticket-checkout:console .
docker tag ticket-checkout:console "$REGISTRY/ticket-checkout:console"
docker push "$REGISTRY/ticket-checkout:console"
```

The image is built for **linux/arm64** to match the ARM64 Fargate task
definitions (Graviton pricing is lower and the Go binaries are static).

Record the image URI:
`<account-id>.dkr.ecr.us-east-1.amazonaws.com/ticket-checkout:console`.

## Stage 5: IAM roles, log groups and the ECS cluster

### 1. ECS execution role

In **IAM** -> **Roles** -> **Create role**:

- Trusted entity type: **AWS service**
- Use case: **Elastic Container Service** -> **Elastic Container Service Task**
  (trust policy principal `ecs-tasks.amazonaws.com`)
- Attach managed policy: `AmazonECSTaskExecutionRolePolicy`
- Role name: `ticket-checkout-ecs-execution-role`
- Tag: `Project=ticket-checkout`

Then add an inline policy (role -> **Add permissions** -> **Create inline
policy** -> JSON) so ECS can inject the secrets into containers:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "secretsmanager:GetSecretValue",
      "Resource": [
        "arn:aws:secretsmanager:us-east-1:<account-id>:secret:ticket-checkout/database-url-*",
        "arn:aws:secretsmanager:us-east-1:<account-id>:secret:ticket-checkout/redis-url-*",
        "arn:aws:secretsmanager:us-east-1:<account-id>:secret:ticket-checkout/smoke-password-*"
      ]
    }
  ]
}
```

Name the policy `ticket-checkout-ecs-secrets`.

### 2. ECS task role

Create a second role the same way (AWS service -> Elastic Container Service ->
Elastic Container Service Task):

- Name: `ticket-checkout-ecs-task-role`
- No permissions attached (the application does not call AWS APIs)
- Tag: `Project=ticket-checkout`

### 3. Log groups

In **CloudWatch** -> **Log groups**, create these four groups with retention
**7 days**, log class Standard, default encryption, tag
`Project=ticket-checkout`:

- `/ecs/ticket-checkout-api`
- `/ecs/ticket-checkout-worker`
- `/ecs/ticket-checkout-migrate`
- `/ecs/ticket-checkout-seed`

### 4. ECS cluster

In **ECS** -> **Clusters** -> **Create cluster**:

- Cluster name: `ticket-checkout-cluster`
- Infrastructure: **AWS Fargate** only (no EC2 instances)
- Container Insights: off (extra cost, not needed for the demo)
- Tag: `Project=ticket-checkout`

## Stage 6: Migrate and seed task definitions

Use the ECS console's JSON editor (**Task definitions** -> **Create new task
definition** -> **Create new task definition with JSON**) with the files in
`deploy/console/task-definitions/`:

- `migrate.json` (family `ticket-checkout-migrate`, command `/app/migrate up`)
- `seed.json` (family `ticket-checkout-seed`, command `/app/migrate seed`)

Both run the same `console` image on ARM64 Fargate, 0.25 vCPU / 0.5 GiB,
`awsvpc`, with the execution role, task role and `DATABASE_URL` secret. The
log groups from Stage 5 are configured as `awslogs` targets.

### Run the migration task

ECS -> **Task definitions** -> `ticket-checkout-migrate` -> **Deploy** ->
**Run task**:

- Launch type: FARGATE, platform version LATEST
- Networking:
  - VPC: `ticket-checkout-vpc`
  - Subnets: the two **public** subnets (tasks need egress to ECR, Secrets
    Manager and CloudWatch Logs; there is no NAT)
  - Security group: `ticket-checkout-migrate-sg` only
  - **Public IP: ENABLED**
- Run the task and wait for status **STOPPED**. Open the task -> **Logs** and
  confirm exit code 0 and the JSON line `migrations applied`.

### Run the seed task

Repeat with family `ticket-checkout-seed` (same networking). The log line is
`seed applied`, and the seed is idempotent.

## Stage 7: API and worker task definitions, internal ALB

### 1. API and worker task definitions

Create these in ECS with the console JSON editor, using
`deploy/console/task-definitions/api.json` and `worker.json`:

- `ticket-checkout-api`: `/app/api`, port 8080, `HTTP_ADDR=:8080`,
  `PG_MAX_CONNS=10`, both secrets, log group `/ecs/ticket-checkout-api`.
- `ticket-checkout-worker`: `/app/worker`, no port mappings,
  `METRICS_ADDR=:9090`, `PG_MAX_CONNS=10`, `MOCK_BEHAVIOR=success`, both
  secrets, log group `/ecs/ticket-checkout-worker`.

Both are the same ARM64 0.25 vCPU / 0.5 GiB image with the same roles.

### 2. Target group

In **EC2** -> **Target groups** -> **Create target group**:

- Target type: **IP addresses**
- Name: `ticket-checkout-api-tg`
- Protocol HTTP, port 8080, IPv4
- VPC: `ticket-checkout-vpc`
- Health checks: HTTP, path `/healthz`, success codes 200, healthy threshold 2,
  unhealthy threshold 3, timeout 5s, interval 15s
- Tag: `Project=ticket-checkout`
- Do not register targets yet; the ECS service registers task IPs.

### 3. Internal Application Load Balancer

In **EC2** -> **Load balancers** -> **Create load balancer** -> **Application
Load Balancer**:

- Name: `ticket-checkout-alb`
- Scheme: **Internal**
- IP address type: IPv4
- VPC: `ticket-checkout-vpc`
- Mappings: the two **private** subnets (`private1-us-east-1a`,
  `private2-us-east-1b`)
- Security group: `ticket-checkout-alb-sg` only (remove default)
- Listener: HTTP port 80, default action forward to
  `ticket-checkout-api-tg`
- Tag: `Project=ticket-checkout`
- Create and wait for state **Active**. Record the ALB DNS name and ARN.

## Stage 8: ECS services

Create both services from **ECS** -> **ticket-checkout-cluster** -> **Services**
-> **Create**.

### API service

- Launch type: **FARGATE**
- Family: `ticket-checkout-api`, revision latest
- Service name: `ticket-checkout-api`
- Desired tasks: **1**
- Deployment type: Rolling update; auto scaling off
- Networking:
  - VPC: `ticket-checkout-vpc`
  - Subnets: the two **public** subnets (public1-us-east-1a, public2-us-east-1b)
    so tasks can reach ECR, Secrets Manager and CloudWatch Logs without NAT
  - Security group: `ticket-checkout-api-sg` only
  - **Public IP: ENABLED**
- Load balancing:
  - Load balancer type: Application Load Balancer
  - Existing load balancer: `ticket-checkout-alb`, listener HTTP 80
  - Existing target group: `ticket-checkout-api-tg`
  - Health check grace period: 30 seconds (if shown)
- Tag: `Project=ticket-checkout`

### Worker service

Same as above, except:

- Family `ticket-checkout-worker`, service name `ticket-checkout-worker`
- No load balancer (`None`)
- Security group `ticket-checkout-worker-sg` only
- Public IP: **ENABLED** (egress only; the group allows no inbound)

After both services are stable, the api task should show **RUNNING** and appear
as **healthy** in `ticket-checkout-api-tg` -> Targets, and both log groups should
contain their startup JSON lines.

## Stage 9: Cognito user pool, app client and smoke user

Work in **Cognito** in `us-east-1`.

### 1. Create the user pool and app client

The current Cognito console uses an application-first flow. From **User pools**
-> **Create user pool**:

- **Define your application**:
  - Application type: **Single-page application (SPA)** (this creates a public
    app client without a client secret)
  - Name your application: `ticket-checkout-users`
- **Configure options**:
  - Options for sign-in identifiers: **Email**
  - Required attributes for sign-up: **email**
  - Return URL: `http://localhost:3000/callback` (unused, but required by the
    wizard)
- Choose **Create user directory** / **Create your application**.

Then adjust the defaults on the new user pool:

1. **Sign-up experience**: edit and turn **self-service sign-up off**.
2. **App clients** -> select the client -> **Authentication flows**: enable
   **ALLOW_USER_PASSWORD_AUTH** (keep `ALLOW_USER_SRP_AUTH` and refresh token
   flow on). Confirm the client is a public client with **no client secret**.
3. **Tags**: add `Project=ticket-checkout`.

Record the **User pool ID** (for example `us-east-1_AbCdEfGhI`) and the
**app client ID**. The JWT issuer is
`https://cognito-idp.us-east-1.amazonaws.com/<user-pool-id>`.

### 2. Create the smoke user

**User pool -> Users -> Create user**:

- Email / username: `smoke@example.com`
- Mark email as verified
- Set a permanent password that meets the policy, for example
  `SmokeTest-2026!Pass` (turn off "require password change on first sign-in"
  if that option is shown)

If the console creates a temporary password instead, make it permanent from
the CLI:

```sh
aws cognito-idp admin-set-user-password --profile ticket --region us-east-1 \
  --user-pool-id <user-pool-id> --username smoke@example.com \
  --password 'SmokeTest-2026!Pass' --permanent
```

### 3. Store the smoke password

In **Secrets Manager** create `ticket-checkout/smoke-password`:
**Other type of secret** -> **Plaintext** with just the password value, tag
`Project=ticket-checkout`, rotation off. The execution role already allows
`ticket-checkout/smoke-password-*`.

## Stage 10: API Gateway HTTP API, VPC link and JWT authorizer

Everything here uses the `us-east-1` endpoint.

### 1. VPC link

**API Gateway** -> **VPC links** -> **Create**:

- Name: `ticket-checkout-vpclink`
- VPC: `ticket-checkout-vpc`
- Subnets: the two **private** subnets (`private1-us-east-1a`,
  `private2-us-east-1b`)
- Security group: `ticket-checkout-vpclink-sg` only
- Tag: `Project=ticket-checkout`

Wait until status is **Available** (a few minutes).

### 2. HTTP API and integration

**APIs** -> **Create API** -> **HTTP API** -> **Build**:

- API name: `ticket-checkout-api`
- If the wizard forces an integration, use the settings below; otherwise skip
  integrations and add one after the API exists.
- Integration:
  - Integration type: private integration (HTTP proxy through VPC link)
  - Method: `ANY`
  - Integration URI: the ALB listener ARN
    `arn:aws:elasticloadbalancing:us-east-1:385361282841:listener/app/ticket-checkout-alb/c6bf147ab0a0a93e/f5d2ffc0d6afd1c3`
  - Connection type: **VPC link**, `ticket-checkout-vpclink`
  - Payload format version: `1.0`
  - **Parameter mapping** (request parameters):
    - `overwrite:path` = `$request.path` (private integrations otherwise
      prepend the stage to the backend path)
    - `overwrite:header.X-User-ID` = `$context.authorizer.claims.sub`
      (overwrites any client-supplied header with the verified Cognito `sub`)
- Tag: `Project=ticket-checkout`

### 3. JWT authorizer

**Authorization** -> **Manage authorizers** -> **Create**:

- Authorizer type: **JWT**
- Name: `cognito`
- Identity source: `$request.header.Authorization`
- Issuer URL:
  `https://cognito-idp.us-east-1.amazonaws.com/us-east-1_mpWqSDF6k`
- Audience: `ri40pgkti653kpm59mmbdgq11`
- Create

### 4. Routes

Create these routes attached to the private integration. No `$default` or
`/metrics` route.

| Method | Path | Authorization |
| --- | --- | --- |
| GET | `/healthz` | none |
| GET | `/readyz` | none |
| GET | `/events` | JWT `cognito` |
| GET | `/events/{id}` | JWT `cognito` |
| GET | `/events/{id}/seats` | JWT `cognito` |
| POST | `/events/{id}/holds` | JWT `cognito` |
| GET | `/holds/{id}` | JWT `cognito` |
| DELETE | `/holds/{id}` | JWT `cognito` |
| POST | `/holds/{id}/payment` | JWT `cognito` |

Confirm the `$default` stage exists with auto-deploy on, and record the invoke
URL `https://<api-id>.execute-api.us-east-1.amazonaws.com`.

## Stage 11: Smoke test

Run the smoke script from the repository root:

```sh
./deploy/smoke.sh
```

It discovers the API, user pool, app client and smoke password from AWS,
signs in through Cognito, and walks the stack through API Gateway:

1. `GET /healthz` and `/readyz` return 200
2. `GET /events` without a token returns 401
3. `GET /events` and `/events/{id}/seats` with the ID token return seeded data
4. `POST /events/{id}/holds` succeeds with a deliberately bogus `X-User-ID`
   header, proving API Gateway overwrites it with the JWT `sub`
5. `POST /holds/{id}/payment` returns 202
6. Polling `GET /holds/{id}` reaches `confirmed` with `payment.status`
   `succeeded` once the worker settles

The script leaves one confirmed order/seat behind; re-run the seed ECS task if
you need a fresh set of available seats.

## Stage 12: Teardown

```sh
./deploy/console-teardown.sh          # dry-run: lists every resource found
./deploy/console-teardown.sh --yes    # deletes them in dependency order
```

The script discovers resources by the `Project=ticket-checkout` tag and the
`ticket-checkout-*` names, removes API Gateway/Cognito/ECS/ALB/RDS/ElastiCache/
ECR/logs/secrets first, waits for asynchronous deletes, then removes security
groups, subnets, route tables, the internet gateway, the VPC and the IAM roles.
RDS and ElastiCache deletion can take several minutes. ECS task definitions
are deregistered rather than deleted because AWS keeps inactive revisions.

After it finishes, verify the account is clean (empty results for the project):

```sh
aws ec2 describe-vpcs --filters Name=tag:Key,Values=Project --profile ticket --region us-east-1
aws ecs list-clusters --profile ticket --region us-east-1
aws rds describe-db-instances --profile ticket --region us-east-1
aws elasticache describe-replication-groups --profile ticket --region us-east-1
```

## Resource names and tags

Use these names consistently; the teardown command and later stages rely on
them.

| Resource | Name |
| --- | --- |
| VPC | `ticket-checkout-vpc` |
| Public subnets (wizard names) | `ticket-checkout-subnet-public1-us-east-1a`, `ticket-checkout-subnet-public2-us-east-1b` |
| Private subnets (wizard names) | `ticket-checkout-subnet-private1-us-east-1a`, `ticket-checkout-subnet-private2-us-east-1b` |
| Security groups | `ticket-checkout-alb-sg`, `ticket-checkout-vpclink-sg`, `ticket-checkout-api-sg`, `ticket-checkout-worker-sg`, `ticket-checkout-migrate-sg`, `ticket-checkout-db-sg`, `ticket-checkout-redis-sg` |
| RDS instance / subnet group | `ticket-checkout-db` / `ticket-checkout-db-subnets` |
| ElastiCache / subnet group | `ticket-checkout-redis` / `ticket-checkout-redis-subnets` |
| ECR repository | `ticket-checkout` |
| ECS cluster | `ticket-checkout-cluster` |
| ECS task definitions | `ticket-checkout-api`, `ticket-checkout-worker`, `ticket-checkout-migrate`, `ticket-checkout-seed` |
| ECS services | `ticket-checkout-api`, `ticket-checkout-worker` |
| ALB / target group | `ticket-checkout-alb` / `ticket-checkout-api-tg` |
| VPC link | `ticket-checkout-vpclink` |
| HTTP API | `ticket-checkout-api` |
| Cognito user pool / app client | `ticket-checkout-users` / `ticket-checkout-web` |
| Log groups | `/ecs/ticket-checkout-api`, `/ecs/ticket-checkout-worker`, `/ecs/ticket-checkout-migrate`, `/ecs/ticket-checkout-seed` |
| Secrets | `ticket-checkout/database-url`, `ticket-checkout/redis-url`, `ticket-checkout/smoke-password` |
