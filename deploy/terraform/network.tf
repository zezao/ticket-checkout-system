data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs      = slice(data.aws_availability_zones.available.names, 0, 2)
  az_index = { for i, az in local.azs : az => i }
  vpc_cidr = "10.20.0.0/16"
}

resource "aws_vpc" "this" {
  cidr_block           = local.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.project}-vpc"
  }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.project}-igw"
  }
}

resource "aws_subnet" "public" {
  for_each = local.az_index

  vpc_id                  = aws_vpc.this.id
  availability_zone       = each.key
  cidr_block              = cidrsubnet(local.vpc_cidr, 4, each.value)
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.project}-public"
  }
}

resource "aws_subnet" "private" {
  for_each = local.az_index

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(local.vpc_cidr, 4, each.value + 8)

  tags = {
    Name = "${var.project}-private"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.project}-rtb-public"
  }
}

resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.project}-rtb-private"
  }
}

resource "aws_route_table_association" "private" {
  for_each = aws_subnet.private

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "vpclink" {
  name        = "${var.project}-vpclink-sg"
  description = "API Gateway VPC link to internal ALB"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.project}-vpclink-sg"
  }
}

resource "aws_security_group" "alb" {
  name        = "${var.project}-alb-sg"
  description = "Internal ALB accepting HTTP from the API Gateway VPC link"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.project}-alb-sg"
  }
}

resource "aws_security_group" "api" {
  name        = "${var.project}-api-sg"
  description = "Fargate api tasks accepting HTTP 8080 from the internal ALB"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.project}-api-sg"
  }
}

resource "aws_security_group" "worker" {
  name        = "${var.project}-worker-sg"
  description = "Fargate worker tasks with no inbound ingress"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.project}-worker-sg"
  }
}

resource "aws_security_group" "migrate" {
  name        = "${var.project}-migrate-sg"
  description = "One-off Fargate migrate and seed tasks with no inbound ingress"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.project}-migrate-sg"
  }
}

resource "aws_security_group" "db" {
  name        = "${var.project}-db-sg"
  description = "RDS PostgreSQL accepting 5432 from api, worker and migrate tasks"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.project}-db-sg"
  }
}

resource "aws_security_group" "redis" {
  name        = "${var.project}-redis-sg"
  description = "ElastiCache Redis accepting 6379 from api and worker tasks"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${var.project}-redis-sg"
  }
}

locals {
  all_sgs = {
    vpclink = aws_security_group.vpclink.id
    alb     = aws_security_group.alb.id
    api     = aws_security_group.api.id
    worker  = aws_security_group.worker.id
    migrate = aws_security_group.migrate.id
    db      = aws_security_group.db.id
    redis   = aws_security_group.redis.id
  }
}

resource "aws_vpc_security_group_egress_rule" "all" {
  for_each = local.all_sgs

  security_group_id = each.value
  description       = "Allow outbound traffic for ${each.key}"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "alb_from_vpclink" {
  security_group_id            = aws_security_group.alb.id
  description                  = "HTTP from the API Gateway VPC link"
  referenced_security_group_id = aws_security_group.vpclink.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

resource "aws_vpc_security_group_ingress_rule" "api_from_alb" {
  security_group_id            = aws_security_group.api.id
  description                  = "HTTP 8080 from the internal ALB"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_ingress_rule" "db_from_tasks" {
  for_each = toset(["api", "worker", "migrate"])

  security_group_id            = aws_security_group.db.id
  description                  = "PostgreSQL from ${each.key} tasks"
  referenced_security_group_id = local.all_sgs[each.key]
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_vpc_security_group_ingress_rule" "redis_from_tasks" {
  for_each = toset(["api", "worker"])

  security_group_id            = aws_security_group.redis.id
  description                  = "Redis from ${each.key} tasks"
  referenced_security_group_id = local.all_sgs[each.key]
  ip_protocol                  = "tcp"
  from_port                    = 6379
  to_port                      = 6379
}
