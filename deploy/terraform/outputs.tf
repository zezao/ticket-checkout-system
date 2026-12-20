output "api_url" {
  description = "Public API Gateway invoke URL."
  value       = aws_apigatewayv2_api.http.api_endpoint
}

output "ecr_repository_url" {
  description = "ECR repository URI for application images."
  value       = aws_ecr_repository.app.repository_url
}

output "ecr_repository_name" {
  description = "ECR repository name."
  value       = aws_ecr_repository.app.name
}

output "cluster_name" {
  value = aws_ecs_cluster.main.name
}

output "api_service_name" {
  value = aws_ecs_service.api.name
}

output "worker_service_name" {
  value = aws_ecs_service.worker.name
}

output "migrate_task_definition_family" {
  value = aws_ecs_task_definition.migrate.family
}

output "seed_task_definition_family" {
  value = aws_ecs_task_definition.seed.family
}

output "public_subnet_ids" {
  value = local.public_subnet_ids
}

output "migrate_security_group_id" {
  value = aws_security_group.migrate.id
}

output "alb_dns_name" {
  value = aws_lb.api.dns_name
}

output "database_endpoint" {
  value = aws_db_instance.db.address
}

output "redis_primary_endpoint" {
  value = aws_elasticache_replication_group.redis.primary_endpoint_address
}

output "user_pool_id" {
  value = aws_cognito_user_pool.users.id
}

output "app_client_id" {
  value = aws_cognito_user_pool_client.web.id
}

output "smoke_password_secret_name" {
  value = aws_secretsmanager_secret.smoke_password.name
}
