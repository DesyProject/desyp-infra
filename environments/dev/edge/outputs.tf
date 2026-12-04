output "alb_security_group_id" {
  description = "Security group attached to the Event API ALB"
  value       = aws_security_group.edge_alb.id
}

output "origin_verify_header_name" {
  description = "Header added by CloudFront and required by the ALB listener rule"
  value       = "X-Desyp-Origin-Verify"
}

output "origin_verify_header_value" {
  description = "Secret header value shared by CloudFront and the ALB listener rule"
  value       = random_password.origin_verify.result
  sensitive   = true
}

output "cloudfront_distribution_id" {
  description = "CloudFront distribution ID"
  value       = try(aws_cloudfront_distribution.edge[0].id, null)
}

output "cloudfront_domain_name" {
  description = "Default CloudFront domain name"
  value       = try(aws_cloudfront_distribution.edge[0].domain_name, null)
}

output "waf_web_acl_arn" {
  description = "CloudFront WAF web ACL ARN"
  value       = aws_wafv2_web_acl.edge.arn
}

output "custom_domain_name" {
  description = "Custom domain loaded from the persistent dev/dns Terraform state"
  value       = try(data.terraform_remote_state.dns[0].outputs.custom_domain_name, null)
}

output "custom_domain_cname_target" {
  description = "CloudFront domain to register as the event-api CNAME in Gabia"
  value       = try(aws_cloudfront_distribution.edge[0].domain_name, null)
}
