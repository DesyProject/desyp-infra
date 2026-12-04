output "custom_domain_name" {
  description = "Event API custom domain managed in the external DNS provider"
  value       = var.custom_domain_name
}

output "certificate_arn" {
  description = "ACM certificate ARN for the CloudFront custom domain"
  value       = aws_acm_certificate.event_api.arn
}

output "certificate_status" {
  description = "Current ACM certificate status"
  value       = aws_acm_certificate.event_api.status
}

output "certificate_validation_records" {
  description = "CNAME records that must be registered in Gabia"
  value = [
    for option in aws_acm_certificate.event_api.domain_validation_options : {
      name  = option.resource_record_name
      type  = option.resource_record_type
      value = option.resource_record_value
    }
  ]
}
