resource "aws_acm_certificate" "event_api" {
  provider = aws.us_east_1

  domain_name       = var.custom_domain_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}
