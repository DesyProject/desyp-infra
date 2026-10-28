output "repository_urls" {
  description = "ECR repository URLs keyed by service name"
  value = {
    for name, repository in aws_ecr_repository.app :
    trimprefix(name, "desyp-dev-") => repository.repository_url
  }
}

output "registry_id" {
  description = "AWS account ID that owns the repositories"
  value       = one(toset([for repository in aws_ecr_repository.app : repository.registry_id]))
}
