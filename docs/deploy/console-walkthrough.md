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

## Resource names and tags

Use these names consistently; the teardown command and later stages rely on
them.

| Resource | Name |
| --- | --- |
| VPC | `ticket-checkout-vpc` |
| Public subnets | `ticket-checkout-public-a`, `ticket-checkout-public-b` |
| Private subnets | `ticket-checkout-private-a`, `ticket-checkout-private-b` |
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
