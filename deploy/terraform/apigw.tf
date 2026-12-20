resource "aws_apigatewayv2_vpc_link" "main" {
  name               = "${var.project}-vpclink"
  subnet_ids         = local.private_subnet_ids
  security_group_ids = [aws_security_group.vpclink.id]

  tags = {
    Name = "${var.project}-vpclink"
  }
}

resource "aws_apigatewayv2_api" "http" {
  name          = "${var.project}-api"
  protocol_type = "HTTP"

  tags = {
    Name = "${var.project}-api"
  }
}

resource "aws_apigatewayv2_authorizer" "cognito" {
  api_id           = aws_apigatewayv2_api.http.id
  authorizer_type  = "JWT"
  name             = "cognito"
  identity_sources = ["$request.header.Authorization"]

  jwt_configuration {
    audience = [aws_cognito_user_pool_client.web.id]
    issuer   = "https://cognito-idp.${var.aws_region}.amazonaws.com/${aws_cognito_user_pool.users.id}"
  }
}

resource "aws_apigatewayv2_integration" "alb" {
  api_id                 = aws_apigatewayv2_api.http.id
  integration_type       = "HTTP_PROXY"
  integration_method     = "ANY"
  connection_type        = "VPC_LINK"
  connection_id          = aws_apigatewayv2_vpc_link.main.id
  integration_uri        = aws_lb_listener.http.arn
  payload_format_version = "1.0"
  timeout_milliseconds   = 30000

  request_parameters = {
    "overwrite:path"             = "$request.path"
    "overwrite:header.X-User-ID" = "$context.authorizer.claims.sub"
  }
}

locals {
  routes = {
    "GET /healthz"             = false
    "GET /readyz"              = false
    "GET /events"              = true
    "GET /events/{id}"         = true
    "GET /events/{id}/seats"   = true
    "POST /events/{id}/holds"  = true
    "GET /holds/{id}"          = true
    "DELETE /holds/{id}"       = true
    "POST /holds/{id}/payment" = true
  }
}

resource "aws_apigatewayv2_route" "routes" {
  for_each = local.routes

  api_id             = aws_apigatewayv2_api.http.id
  route_key          = each.key
  target             = "integrations/${aws_apigatewayv2_integration.alb.id}"
  authorization_type = each.value ? "JWT" : "NONE"
  authorizer_id      = each.value ? aws_apigatewayv2_authorizer.cognito.id : null
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.http.id
  name        = "$default"
  auto_deploy = true

  tags = {
    Name = "${var.project}-default"
  }

  depends_on = [aws_apigatewayv2_route.routes]
}
