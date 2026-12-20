variable "aws_region" {
  description = "AWS region for the stack (cheapest full-feature region)."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Project prefix used for names and tags."
  type        = string
  default     = "ticket-checkout"
}

variable "image_tag" {
  description = "Tag of the image in ECR to deploy (CI uses the commit SHA)."
  type        = string
  default     = "latest"
}

variable "api_desired_count" {
  description = "Fixed Fargate task count for the API service (no autoscaling in v1)."
  type        = number
  default     = 1
}

variable "worker_desired_count" {
  description = "Fixed Fargate task count for the worker service (no autoscaling in v1)."
  type        = number
  default     = 1
}
