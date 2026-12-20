locals {
  public_subnet_ids  = [for az in local.azs : aws_subnet.public[az].id]
  private_subnet_ids = [for az in local.azs : aws_subnet.private[az].id]
}

# ------------------------------------------------------------------ RDS PostgreSQL

resource "random_password" "db" {
  length  = 24
  special = false
}

resource "aws_db_subnet_group" "db" {
  name       = "${var.project}-db-subnets"
  subnet_ids = local.private_subnet_ids

  tags = {
    Name = "${var.project}-db-subnets"
  }
}

resource "aws_db_instance" "db" {
  identifier             = "${var.project}-db"
  engine                 = "postgres"
  engine_version         = "17"
  instance_class         = "db.t4g.micro"
  allocated_storage      = 20
  storage_type           = "gp2"
  db_name                = "tickets"
  username               = "tickets_admin"
  password               = random_password.db.result
  port                   = 5432
  multi_az               = false
  publicly_accessible    = false
  vpc_security_group_ids = [aws_security_group.db.id]
  db_subnet_group_name   = aws_db_subnet_group.db.name

  backup_retention_period      = 1
  skip_final_snapshot          = true
  deletion_protection          = false
  auto_minor_version_upgrade   = false
  performance_insights_enabled = false
  monitoring_interval          = 0
  apply_immediately            = true

  tags = {
    Name = "${var.project}-db"
  }

  lifecycle {
    ignore_changes = [engine_version]
  }
}

resource "aws_secretsmanager_secret" "database_url" {
  name                    = "${var.project}/database-url"
  description             = "PostgreSQL connection URL for the ticket checkout API and worker"
  recovery_window_in_days = 0

  tags = {
    Name = "${var.project}/database-url"
  }
}

resource "aws_secretsmanager_secret_version" "database_url" {
  secret_id     = aws_secretsmanager_secret.database_url.id
  secret_string = "postgres://tickets_admin:${random_password.db.result}@${aws_db_instance.db.address}:5432/tickets?sslmode=require"
}

# ----------------------------------------------------------------- ElastiCache Redis

resource "random_password" "redis" {
  length  = 32
  special = false
}

resource "aws_elasticache_subnet_group" "redis" {
  name       = "${var.project}-redis-subnets"
  subnet_ids = local.private_subnet_ids

  tags = {
    Name = "${var.project}-redis-subnets"
  }
}

resource "aws_elasticache_replication_group" "redis" {
  replication_group_id       = "${var.project}-redis"
  description                = "ticket checkout seat map cache and rate limiter"
  engine                     = "redis"
  engine_version             = "7.1"
  node_type                  = "cache.t4g.micro"
  num_cache_clusters         = 1
  port                       = 6379
  parameter_group_name       = "default.redis7"
  subnet_group_name          = aws_elasticache_subnet_group.redis.name
  security_group_ids         = [aws_security_group.redis.id]
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  auth_token                 = random_password.redis.result
  automatic_failover_enabled = false
  multi_az_enabled           = false
  snapshot_retention_limit   = 0
  apply_immediately          = true

  tags = {
    Name = "${var.project}-redis"
  }
}

resource "aws_secretsmanager_secret" "redis_url" {
  name                    = "${var.project}/redis-url"
  description             = "Redis TLS connection URL for the ticket checkout API and worker"
  recovery_window_in_days = 0

  tags = {
    Name = "${var.project}/redis-url"
  }
}

resource "aws_secretsmanager_secret_version" "redis_url" {
  secret_id     = aws_secretsmanager_secret.redis_url.id
  secret_string = "rediss://:${random_password.redis.result}@${aws_elasticache_replication_group.redis.primary_endpoint_address}:6379/0"
}

# ------------------------------------------------------------------------- Cognito

resource "aws_cognito_user_pool" "users" {
  name                     = "${var.project}-users"
  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]
  mfa_configuration        = "OFF"
  deletion_protection      = "INACTIVE"

  password_policy {
    minimum_length    = 8
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = true
  }

  admin_create_user_config {
    allow_admin_create_user_only = true
  }

  tags = {
    Name = "${var.project}-users"
  }
}

resource "aws_cognito_user_pool_client" "web" {
  name            = "${var.project}-web"
  user_pool_id    = aws_cognito_user_pool.users.id
  generate_secret = false

  explicit_auth_flows = [
    "ALLOW_USER_PASSWORD_AUTH",
    "ALLOW_USER_SRP_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH",
  ]

  prevent_user_existence_errors = "ENABLED"
}

resource "random_password" "smoke" {
  length           = 20
  special          = true
  override_special = "!@#%^*-_"
}

resource "aws_secretsmanager_secret" "smoke_password" {
  name                    = "${var.project}/smoke-password"
  description             = "Password for the Cognito smoke test user"
  recovery_window_in_days = 0

  tags = {
    Name = "${var.project}/smoke-password"
  }
}

resource "aws_secretsmanager_secret_version" "smoke_password" {
  secret_id     = aws_secretsmanager_secret.smoke_password.id
  secret_string = random_password.smoke.result
}

resource "aws_cognito_user" "smoke" {
  user_pool_id   = aws_cognito_user_pool.users.id
  username       = "smoke@example.com"
  password       = random_password.smoke.result
  message_action = "SUPPRESS"

  attributes = {
    email          = "smoke@example.com"
    email_verified = "true"
  }
}
