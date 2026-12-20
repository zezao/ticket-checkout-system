#!/usr/bin/env bash
# Run a one-off ECS Fargate task for a customer task definition family and wait
# for it to stop. Exits non-zero if the container exit code is non-zero.
#
# Usage: deploy/run-ecs-task.sh <task-definition-family>

set -euo pipefail

FAMILY="${1:-}"
if [ -z "$FAMILY" ]; then
  echo "usage: $0 <task-definition-family>" >&2
  exit 2
fi

if [ -n "${AWS_PROFILE:-}" ] || [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
  export AWS_PROFILE="${AWS_PROFILE:-ticket}"
fi
AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION

AWS=(aws --region "$AWS_REGION" --cli-connect-timeout 1)
if [ -n "${AWS_PROFILE:-}" ]; then
  AWS=(aws --profile "$AWS_PROFILE" --region "$AWS_REGION" --cli-connect-timeout 1)
fi

PROJECT="${PROJECT:-ticket-checkout}"
CLUSTER="${CLUSTER:-${PROJECT}-cluster}"

if [ -n "${TASK_SUBNETS:-}" ]; then
  SUBNETS="$TASK_SUBNETS"
else
  SUBNETS=$("${AWS[@]}" ec2 describe-subnets \
    --filters "Name=tag:Name,Values=${PROJECT}-public" \
    --query 'Subnets[].SubnetId' --output text | tr '\t' ',')
fi
if [ -n "${TASK_SECURITY_GROUP:-}" ]; then
  SG="$TASK_SECURITY_GROUP"
else
  SG=$("${AWS[@]}" ec2 describe-security-groups \
    --filters "Name=group-name,Values=${PROJECT}-migrate-sg" \
    --query 'SecurityGroups[0].GroupId' --output text)
fi
if [ -z "$SUBNETS" ] || [ "$SUBNETS" = "None" ] || [ -z "$SG" ] || [ "$SG" = "None" ]; then
  echo "could not discover public subnets or migrate security group" >&2
  exit 1
fi

NETWORK="awsvpcConfiguration={subnets=[${SUBNETS}],securityGroups=[${SG}],assignPublicIp=ENABLED}"

echo "running task family=${FAMILY} cluster=${CLUSTER}"
TASK_ARN=$("${AWS[@]}" ecs run-task \
  --cluster "$CLUSTER" \
  --task-definition "$FAMILY" \
  --launch-type FARGATE \
  --network-configuration "$NETWORK" \
  --query 'tasks[0].taskArn' --output text)
if [ -z "$TASK_ARN" ] || [ "$TASK_ARN" = "None" ]; then
  echo "run-task returned no task" >&2
  exit 1
fi
echo "task=${TASK_ARN}"

"${AWS[@]}" ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK_ARN"

EXIT_CODE=$("${AWS[@]}" ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
  --query 'tasks[0].containers[0].exitCode' --output text)
REASON=$("${AWS[@]}" ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
  --query 'tasks[0].stoppedReason' --output text)

if [ "$EXIT_CODE" != "0" ]; then
  echo "task failed: exit=${EXIT_CODE} reason=${REASON}" >&2
  TASK_ID="${TASK_ARN##*/}"
  CONTAINER="${FAMILY#${PROJECT}-}"
  LOG_GROUP="/ecs/${PROJECT}-${CONTAINER}"
  STREAM="ecs/${CONTAINER}/${TASK_ID}"
  echo "logs (${LOG_GROUP} ${STREAM}):" >&2
  "${AWS[@]}" logs get-log-events --log-group-name "$LOG_GROUP" \
    --log-stream-name "$STREAM" --limit 50 \
    --query 'events[].message' --output text >&2 || true
  exit 1
fi

echo "task succeeded: ${FAMILY}"
