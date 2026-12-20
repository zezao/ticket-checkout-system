#!/usr/bin/env bash
# One-time bootstrap for the Terraform remote state bucket and the GitHub
# Actions OIDC deploy role. Idempotent; safe to re-run.
#
# The state bucket and deploy role are intentionally not deleted by terraform
# destroy: they hold the state and the CI identity needed to re-apply.

set -euo pipefail

AWS_PROFILE="${AWS_PROFILE:-ticket}"
AWS_REGION="${AWS_REGION:-us-east-1}"
PROJECT="${PROJECT:-ticket-checkout}"
GITHUB_REPO="${GITHUB_REPO:-zezao/ticket-checkout-system}"
export AWS_PROFILE AWS_REGION

AWS=(aws --profile "$AWS_PROFILE" --region "$AWS_REGION" --cli-connect-timeout 1)

ACCOUNT_ID=$("${AWS[@]}" sts get-caller-identity --query Account --output text)
BUCKET="${PROJECT}-tfstate-${ACCOUNT_ID}"
ROLE="${PROJECT}-github-deploy"
OIDC_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"

say() { printf '%s\n' "$*"; }

say "account=$ACCOUNT_ID region=$AWS_REGION"

# ------------------------------------------------------------- S3 state bucket
if "${AWS[@]}" s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  say "state bucket exists: $BUCKET"
else
  if [ "$AWS_REGION" = "us-east-1" ]; then
    "${AWS[@]}" s3api create-bucket --bucket "$BUCKET" --region "$AWS_REGION" >/dev/null
  else
    "${AWS[@]}" s3api create-bucket --bucket "$BUCKET" --region "$AWS_REGION" \
      --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
  fi
  say "created state bucket: $BUCKET"
fi

"${AWS[@]}" s3api put-bucket-versioning --bucket "$BUCKET" \
  --versioning-configuration Status=Enabled
"${AWS[@]}" s3api put-bucket-encryption --bucket "$BUCKET" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
"${AWS[@]}" s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration \
  'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
"${AWS[@]}" s3api put-bucket-tagging --bucket "$BUCKET" \
  --tagging "TagSet=[{Key=Project,Value=${PROJECT}}]"
say "state bucket configured: versioning, SSE-S3, public access blocked, tagged"

# ------------------------------------------------------ GitHub OIDC provider
if "${AWS[@]}" iam list-open-id-connect-providers \
  --query 'OpenIDConnectProviderList[].Arn' --output text |
  grep -q 'token.actions.githubusercontent.com'; then
  say "GitHub OIDC provider exists"
else
  "${AWS[@]}" iam create-open-id-connect-provider \
    --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com \
    --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 1c58a3a8518e8759bf075b76b750d4f2df264fcd \
    >/dev/null
  say "created GitHub OIDC provider"
fi

# ------------------------------------------------------------ deploy IAM role
GITHUB_OWNER="${GITHUB_REPO%%/*}"
GITHUB_NAME="${GITHUB_REPO#*/}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/trust.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "${OIDC_ARN}"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
        },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": [
            "repo:${GITHUB_REPO}:ref:refs/heads/main",
            "repo:${GITHUB_OWNER}@*/${GITHUB_NAME}@*:ref:refs/heads/main"
          ]
        }
      }
    }
  ]
}
EOF

if "${AWS[@]}" iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  "${AWS[@]}" iam update-assume-role-policy --role-name "$ROLE" \
    --policy-document "file://${TMP}/trust.json"
  say "updated trust policy for role: $ROLE"
else
  "${AWS[@]}" iam create-role --role-name "$ROLE" \
    --assume-role-policy-document "file://${TMP}/trust.json" \
    --description "GitHub Actions deploy role for ${GITHUB_REPO}" \
    --tags "Key=Project,Value=${PROJECT}" >/dev/null
  say "created deploy role: $ROLE"
fi
"${AWS[@]}" iam attach-role-policy --role-name "$ROLE" \
  --policy-arn arn:aws:iam::aws:policy/AdministratorAccess

ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE}"
say ""
say "bootstrap complete"
say "  TF state bucket: $BUCKET"
say "  deploy role:     $ROLE_ARN"
say ""
say "Add this GitHub repository variable (Settings -> Secrets and variables -> Actions -> Variables):"
say "  AWS_ROLE_ARN = $ROLE_ARN"
say "  (optional) AWS_REGION = $AWS_REGION"
