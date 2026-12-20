#!/usr/bin/env bash
# Tag-based teardown for the manually deployed console stack.
#
# Dry-run by default: lists what would be deleted. Pass --yes to delete.
# Resources are discovered by the Project=ticket-checkout tag and the
# ticket-checkout-* naming convention, then removed in dependency order.

set -euo pipefail

YES=0
case "${1:-}" in
  --yes) YES=1 ;;
  "") ;;
  *)
    echo "usage: $0 [--yes]" >&2
    exit 2
    ;;
esac

AWS_PROFILE="${AWS_PROFILE:-ticket}"
AWS_REGION="${AWS_REGION:-us-east-1}"
PROJECT="ticket-checkout"
PREFIX="ticket-checkout"
PREFIX_DASH="ticket-checkout-"
export AWS_PROFILE AWS_REGION

AWS=(aws --profile "$AWS_PROFILE" --region "$AWS_REGION" --cli-connect-timeout 1)

say() { printf '%s\n' "$*"; }
have() { [ -n "${1:-}" ] && [ "$1" != "None" ]; }

ACCOUNT_ID=$("${AWS[@]}" sts get-caller-identity --query Account --output text)
say "account=$ACCOUNT_ID region=$AWS_REGION mode=$([ "$YES" -eq 1 ] && echo delete || echo dry-run)"

VPC_ID=$("${AWS[@]}" ec2 describe-vpcs \
  --filters "Name=tag:Name,Values=${PREFIX}-vpc" \
  --query 'Vpcs[0].VpcId' --output text 2>/dev/null || true)
have "$VPC_ID" || VPC_ID=""

# ---------------------------------------------------------------- API Gateway
API_IDS=$("${AWS[@]}" apigatewayv2 get-apis \
  --query "Items[?starts_with(Name,'${PREFIX}')].ApiId" --output text 2>/dev/null || true)
for id in $API_IDS; do
  say "api gateway api: $id"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" apigatewayv2 delete-api --api-id "$id"
  fi
done

VPC_LINK_IDS=$("${AWS[@]}" apigatewayv2 get-vpc-links \
  --query "Items[?starts_with(Name,'${PREFIX}')].VpcLinkId" --output text 2>/dev/null || true)
for id in $VPC_LINK_IDS; do
  say "api gateway vpc link: $id"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" apigatewayv2 delete-vpc-link --vpc-link-id "$id"
  fi
done
if [ "$YES" -eq 1 ] && have "$VPC_LINK_IDS"; then
  say "waiting for vpc links to be deleted..."
  vpc_links_gone=0
  for _ in $(seq 1 60); do
    left=$("${AWS[@]}" apigatewayv2 get-vpc-links \
      --query "length(Items[?starts_with(Name,'${PREFIX}')])" --output text 2>/dev/null || echo 0)
    if [ "$left" = "0" ]; then
      vpc_links_gone=1
      break
    fi
    sleep 5
  done
  if [ "$vpc_links_gone" -ne 1 ]; then
    say "ERROR: vpc links still present after wait" >&2
    exit 1
  fi
fi

# -------------------------------------------------------------------- Cognito
POOL_IDS=""
POOLS=$("${AWS[@]}" cognito-idp list-user-pools --max-results 60 \
  --query 'UserPools[].Id' --output text 2>/dev/null || true)
for pool in $POOLS; do
  tag=$("${AWS[@]}" cognito-idp list-tags-for-resource \
    --resource-arn "arn:aws:cognito-idp:${AWS_REGION}:${ACCOUNT_ID}:userpool/${pool}" \
    --query 'Tags.Project' --output text 2>/dev/null || true)
  if [ "$tag" = "$PROJECT" ]; then
    POOL_IDS="$POOL_IDS $pool"
  fi
done
for pool in $POOL_IDS; do
  say "cognito user pool: $pool"
  if [ "$YES" -eq 1 ]; then
    # The current console enables deletion protection by default.
    "${AWS[@]}" cognito-idp update-user-pool --user-pool-id "$pool" \
      --deletion-protection INACTIVE >/dev/null
    # The application-first wizard also creates a hosted domain.
    domain=$("${AWS[@]}" cognito-idp describe-user-pool --user-pool-id "$pool" \
      --query 'UserPool.Domain' --output text 2>/dev/null || true)
    if have "$domain"; then
      say "cognito domain: $domain"
      "${AWS[@]}" cognito-idp delete-user-pool-domain \
        --user-pool-id "$pool" --domain "$domain"
      for _ in $(seq 1 24); do
        if ! "${AWS[@]}" cognito-idp describe-user-pool-domain \
          --domain "$domain" >/dev/null 2>&1; then break; fi
        sleep 5
      done
    fi
    "${AWS[@]}" cognito-idp delete-user-pool --user-pool-id "$pool"
  fi
done

# ------------------------------------------------------------------------ ECS
CLUSTER="${PREFIX}-cluster"
if "${AWS[@]}" ecs describe-clusters --clusters "$CLUSTER" \
  --query 'clusters[?status==`ACTIVE`].clusterName' --output text 2>/dev/null | grep -q .; then
  SERVICES=$("${AWS[@]}" ecs list-services --cluster "$CLUSTER" \
    --query 'serviceArns[]' --output text 2>/dev/null || true)
  for svc_arn in $SERVICES; do
    svc="${svc_arn##*/}"
    say "ecs service: $svc"
    if [ "$YES" -eq 1 ]; then
      "${AWS[@]}" ecs update-service --cluster "$CLUSTER" --service "$svc" --desired-count 0 >/dev/null
      "${AWS[@]}" ecs delete-service --cluster "$CLUSTER" --service "$svc" --force >/dev/null
    fi
  done
  if [ "$YES" -eq 1 ] && have "$SERVICES"; then
    say "waiting for ecs services to drain..."
    services_gone=0
    for _ in $(seq 1 60); do
      active=$("${AWS[@]}" ecs describe-services --cluster "$CLUSTER" \
        --services $SERVICES --query 'length(services[?status==`ACTIVE`])' --output text 2>/dev/null || echo 0)
      if [ "$active" = "0" ]; then
        services_gone=1
        break
      fi
      sleep 5
    done
    if [ "$services_gone" -ne 1 ]; then
      say "ERROR: ecs services still active in ${CLUSTER}" >&2
      exit 1
    fi
  fi
  say "ecs cluster: $CLUSTER"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" ecs delete-cluster --cluster "$CLUSTER" >/dev/null
  fi
fi

TASK_DEFS=$("${AWS[@]}" ecs list-task-definitions \
  --status ACTIVE --query 'taskDefinitionArns[]' --output text 2>/dev/null || true)
for td in $TASK_DEFS; do
  case "$td" in
    */"${PREFIX_DASH}"*)
      say "ecs task definition (deregister only): $td"
      if [ "$YES" -eq 1 ]; then
        "${AWS[@]}" ecs deregister-task-definition --task-definition "$td" >/dev/null
      fi
      ;;
  esac
done

# ------------------------------------------------------------------------ ALB
LB_ARNS=$("${AWS[@]}" elbv2 describe-load-balancers \
  --query "LoadBalancers[?starts_with(LoadBalancerName,'${PREFIX}')].LoadBalancerArn" --output text 2>/dev/null || true)
for lb in $LB_ARNS; do
  say "load balancer: $lb"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" elbv2 delete-load-balancer --load-balancer-arn "$lb"
  fi
done
if [ "$YES" -eq 1 ] && have "$LB_ARNS"; then
  say "waiting for load balancer to be deleted..."
  lbs_gone=0
  for _ in $(seq 1 60); do
    left=$("${AWS[@]}" elbv2 describe-load-balancers \
      --query "length(LoadBalancers[?starts_with(LoadBalancerName,'${PREFIX}')])" --output text 2>/dev/null || echo 0)
    if [ "$left" = "0" ]; then
      lbs_gone=1
      break
    fi
    sleep 5
  done
  if [ "$lbs_gone" -ne 1 ]; then
    say "ERROR: load balancer still present after wait" >&2
    exit 1
  fi
fi

TG_ARNS=$("${AWS[@]}" elbv2 describe-target-groups \
  --query "TargetGroups[?starts_with(TargetGroupName,'${PREFIX}')].TargetGroupArn" --output text 2>/dev/null || true)
for tg in $TG_ARNS; do
  say "target group: $tg"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" elbv2 delete-target-group --target-group-arn "$tg"
  fi
done

# ----------------------------------------------------------- logs and secrets
LOG_GROUPS=$("${AWS[@]}" logs describe-log-groups \
  --log-group-name-prefix "/ecs/${PREFIX}-" \
  --query 'logGroups[].logGroupName' --output text 2>/dev/null || true)
for lg in $LOG_GROUPS; do
  say "log group: $lg"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" logs delete-log-group --log-group-name "$lg"
  fi
done

SECRET_NAMES=$("${AWS[@]}" secretsmanager list-secrets --max-results 100 \
  --query 'SecretList[].Name' --output text 2>/dev/null || true)
for secret in $SECRET_NAMES; do
  case "$secret" in
    "${PREFIX}/"*)
      say "secret: $secret"
      if [ "$YES" -eq 1 ]; then
        "${AWS[@]}" secretsmanager delete-secret --secret-id "$secret" \
          --force-delete-without-recovery >/dev/null
      fi
      ;;
  esac
done

# ------------------------------------------------------------------------ RDS
DB_IDS=$("${AWS[@]}" rds describe-db-instances \
  --query "DBInstances[?starts_with(DBInstanceIdentifier,'${PREFIX}')].DBInstanceIdentifier" --output text 2>/dev/null || true)
for db in $DB_IDS; do
  say "rds instance: $db"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" rds delete-db-instance --db-instance-identifier "$db" \
      --skip-final-snapshot --delete-automated-backups >/dev/null
  fi
done
if [ "$YES" -eq 1 ]; then
  for db in $DB_IDS; do
    say "waiting for rds instance $db to be deleted..."
    "${AWS[@]}" rds wait db-instance-deleted --db-instance-identifier "$db"
  done
fi
DB_SUBNETS=$("${AWS[@]}" rds describe-db-subnet-groups \
  --query "DBSubnetGroups[?starts_with(DBSubnetGroupName,'${PREFIX}')].DBSubnetGroupName" --output text 2>/dev/null || true)
for sg in $DB_SUBNETS; do
  say "rds subnet group: $sg"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" rds delete-db-subnet-group --db-subnet-group-name "$sg"
  fi
done

# ----------------------------------------------------------------- ElastiCache
RG_IDS=$("${AWS[@]}" elasticache describe-replication-groups \
  --query "ReplicationGroups[?starts_with(ReplicationGroupId,'${PREFIX}')].ReplicationGroupId" --output text 2>/dev/null || true)
for rg in $RG_IDS; do
  say "elasticache replication group: $rg"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" elasticache delete-replication-group --replication-group-id "$rg" >/dev/null
  fi
done
if [ "$YES" -eq 1 ] && have "$RG_IDS"; then
  say "waiting for elasticache replication groups to be deleted..."
  rgs_gone=0
  for _ in $(seq 1 90); do
    left=$("${AWS[@]}" elasticache describe-replication-groups \
      --query "length(ReplicationGroups[?starts_with(ReplicationGroupId,'${PREFIX}')])" --output text 2>/dev/null || echo 0)
    if [ "$left" = "0" ]; then
      rgs_gone=1
      break
    fi
    sleep 5
  done
  if [ "$rgs_gone" -ne 1 ]; then
    say "ERROR: elasticache replication groups still present after wait" >&2
    exit 1
  fi
fi
CACHE_SUBNETS=$("${AWS[@]}" elasticache describe-cache-subnet-groups \
  --query "CacheSubnetGroups[?starts_with(CacheSubnetGroupName,'${PREFIX}')].CacheSubnetGroupName" --output text 2>/dev/null || true)
for cg in $CACHE_SUBNETS; do
  say "elasticache subnet group: $cg"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" elasticache delete-cache-subnet-group --cache-subnet-group-name "$cg"
  fi
done

# ------------------------------------------------------------------------ ECR
REPOS=$("${AWS[@]}" ecr describe-repositories \
  --query "repositories[?starts_with(repositoryName,'${PREFIX}')].repositoryName" --output text 2>/dev/null || true)
for repo in $REPOS; do
  say "ecr repository: $repo"
  if [ "$YES" -eq 1 ]; then
    "${AWS[@]}" ecr delete-repository --repository-name "$repo" --force >/dev/null
  fi
done

# ---------------------------------------------------- security groups and VPC
if have "$VPC_ID"; then
  if [ "$YES" -eq 0 ]; then
    SG_NAMES=$("${AWS[@]}" ec2 describe-security-groups \
      --filters "Name=vpc-id,Values=${VPC_ID}" \
      --query "SecurityGroups[?GroupName!='default' && starts_with(GroupName,'${PREFIX}')].[GroupName,GroupId]" --output text 2>/dev/null || true)
    while IFS=$'\t' read -r name sg_id; do
      [ -z "$name" ] && continue
      say "security group: $name ($sg_id)"
    done <<EOF
$SG_NAMES
EOF
  else
    # Groups reference each other (api -> alb -> vpclink, db/redis -> api/worker),
    # so delete them in repeated passes until none remain.
    sgs_gone=0
    for _ in $(seq 1 24); do
      SG_LIST=$("${AWS[@]}" ec2 describe-security-groups \
        --filters "Name=vpc-id,Values=${VPC_ID}" \
        --query "SecurityGroups[?GroupName!='default' && starts_with(GroupName,'${PREFIX}')].[GroupName,GroupId]" --output text 2>/dev/null || true)
      if [ -z "$SG_LIST" ]; then
        sgs_gone=1
        break
      fi
      while IFS=$'\t' read -r name sg_id; do
        [ -z "$name" ] && continue
        if "${AWS[@]}" ec2 delete-security-group --group-id "$sg_id" >/dev/null 2>&1; then
          say "security group: $name ($sg_id)"
        fi
      done <<EOF
$SG_LIST
EOF
      sleep 5
    done
    if [ "$sgs_gone" -ne 1 ]; then
      say "ERROR: security groups still present in ${VPC_ID}" >&2
      exit 1
    fi
  fi

  SUBNET_IDS=$("${AWS[@]}" ec2 describe-subnets \
    --filters "Name=vpc-id,Values=${VPC_ID}" \
    --query 'Subnets[].SubnetId' --output text 2>/dev/null || true)
  for subnet in $SUBNET_IDS; do
    say "subnet: $subnet"
    if [ "$YES" -eq 1 ]; then
      "${AWS[@]}" ec2 delete-subnet --subnet-id "$subnet" >/dev/null
    fi
  done

  IGW_IDS=$("${AWS[@]}" ec2 describe-internet-gateways \
    --filters "Name=attachment.vpc-id,Values=${VPC_ID}" \
    --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null || true)
  for igw in $IGW_IDS; do
    say "internet gateway: $igw"
    if [ "$YES" -eq 1 ]; then
      "${AWS[@]}" ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$VPC_ID"
      "${AWS[@]}" ec2 delete-internet-gateway --internet-gateway-id "$igw"
    fi
  done

  RTB_IDS=$("${AWS[@]}" ec2 describe-route-tables \
    --filters "Name=vpc-id,Values=${VPC_ID}" \
    --query 'RouteTables[?Associations[?Main==`true`] | length(@) == `0`].RouteTableId' --output text 2>/dev/null || true)
  for rtb in $RTB_IDS; do
    say "route table: $rtb"
    if [ "$YES" -eq 1 ]; then
      "${AWS[@]}" ec2 delete-route-table --route-table-id "$rtb" >/dev/null
    fi
  done

  say "vpc: $VPC_ID"
  if [ "$YES" -eq 1 ]; then
    vpc_gone=0
    for _ in $(seq 1 30); do
      if "${AWS[@]}" ec2 delete-vpc --vpc-id "$VPC_ID" >/dev/null 2>&1; then
        vpc_gone=1
        break
      fi
      sleep 5
    done
    if [ "$vpc_gone" -ne 1 ]; then
      say "ERROR: could not delete vpc ${VPC_ID}" >&2
      exit 1
    fi
  fi
fi

# ------------------------------------------------------------------------ IAM
for role in "${PREFIX}-ecs-execution-role" "${PREFIX}-ecs-task-role"; do
  if "${AWS[@]}" iam get-role --role-name "$role" >/dev/null 2>&1; then
    say "iam role: $role"
    if [ "$YES" -eq 1 ]; then
      for policy in $("${AWS[@]}" iam list-attached-role-policies --role-name "$role" \
        --query 'AttachedPolicies[].PolicyArn' --output text); do
        "${AWS[@]}" iam detach-role-policy --role-name "$role" --policy-arn "$policy"
      done
      for policy in $("${AWS[@]}" iam list-role-policies --role-name "$role" \
        --query 'PolicyNames[]' --output text); do
        "${AWS[@]}" iam delete-role-policy --role-name "$role" --policy-name "$policy"
      done
      "${AWS[@]}" iam delete-role --role-name "$role"
    fi
  fi
done

say "teardown complete (mode=$([ "$YES" -eq 1 ] && echo delete || echo dry-run))"
