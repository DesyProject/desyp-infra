data "terraform_remote_state" "network" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/network/terraform.tfstate"
    region = "ap-northeast-2"
  }
}


data "aws_eks_cluster" "event" {
  name = "desyp-dev-eks"
}

data "aws_ec2_managed_prefix_list" "cloudfront_origin" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

resource "random_password" "origin_verify" {
  length  = 48
  special = false
}

resource "aws_security_group" "edge_alb" {
  name        = "desyp-dev-event-edge-alb"
  description = "Allow Event API ALB access only from CloudFront origins"
  vpc_id      = data.terraform_remote_state.network.outputs.vpc_id

  tags = {
    Name = "desyp-dev-event-edge-alb"
  }
}

resource "aws_vpc_security_group_ingress_rule" "cloudfront_http" {
  security_group_id = aws_security_group.edge_alb.id
  description       = "CloudFront origin-facing traffic"
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront_origin.id
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "event_api" {
  security_group_id            = aws_security_group.edge_alb.id
  description                  = "Event API Pod targets"
  referenced_security_group_id = data.aws_eks_cluster.event.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}


resource "aws_vpc_security_group_ingress_rule" "edge_alb_to_event_api" {
  security_group_id            = data.aws_eks_cluster.event.vpc_config[0].cluster_security_group_id
  description                  = "Event API traffic from edge ALB"
  referenced_security_group_id = aws_security_group.edge_alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_route53_zone" "custom" {
  count = var.custom_domain_name == "" ? 0 : 1

  name = var.custom_domain_name
}

resource "aws_acm_certificate" "custom" {
  count    = var.enable_custom_domain ? 1 : 0
  provider = aws.us_east_1

  domain_name       = var.custom_domain_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = var.custom_domain_name != ""
      error_message = "custom_domain_name must be set when enable_custom_domain is true."
    }
  }
}

locals {
  certificate_validation_options = var.enable_custom_domain ? {
    for option in aws_acm_certificate.custom[0].domain_validation_options :
    option.domain_name => {
      name   = option.resource_record_name
      record = option.resource_record_value
      type   = option.resource_record_type
    }
  } : {}
}

resource "aws_route53_record" "certificate_validation" {
  for_each = local.certificate_validation_options

  zone_id = aws_route53_zone.custom[0].zone_id
  name    = each.value.name
  type    = each.value.type
  records = [each.value.record]
  ttl     = 60
}

resource "aws_acm_certificate_validation" "custom" {
  count    = var.enable_custom_domain ? 1 : 0
  provider = aws.us_east_1

  certificate_arn = aws_acm_certificate.custom[0].arn
  validation_record_fqdns = [
    for record in aws_route53_record.certificate_validation :
    record.fqdn
  ]
}

resource "aws_wafv2_web_acl" "edge" {
  provider = aws.us_east_1

  name        = "desyp-dev-event-edge"
  description = "CloudFront protection for the DesyP Event API"
  scope       = "CLOUDFRONT"

  default_action {
    allow {}
  }

  rule {
    name     = "AWSManagedRulesCommonRuleSet"
    priority = 10

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "desyp-common-rule-set"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesKnownBadInputsRuleSet"
    priority = 20

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "desyp-known-bad-inputs"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "PerIpRateLimit"
    priority = 30

    action {
      block {}
    }

    statement {
      rate_based_statement {
        aggregate_key_type = "IP"
        limit              = var.waf_rate_limit
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "desyp-per-ip-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "desyp-event-edge"
    sampled_requests_enabled   = true
  }
}

resource "aws_cloudfront_distribution" "edge" {
  count = var.alb_dns_name == "" ? 0 : 1

  enabled         = true
  is_ipv6_enabled = true
  comment         = "DesyP Event API edge"
  price_class     = "PriceClass_200"
  aliases         = var.enable_custom_domain ? [var.custom_domain_name] : []
  web_acl_id      = aws_wafv2_web_acl.edge.arn

  origin {
    domain_name = var.alb_dns_name
    origin_id   = "event-api-alb"

    custom_header {
      name  = "X-Desyp-Origin-Verify"
      value = random_password.origin_verify.result
    }

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id         = "event-api-alb"
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
    cached_methods           = ["GET", "HEAD", "OPTIONS"]
    compress                 = true
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = !var.enable_custom_domain
    acm_certificate_arn = var.enable_custom_domain ? (
      aws_acm_certificate_validation.custom[0].certificate_arn
    ) : null
    ssl_support_method       = var.enable_custom_domain ? "sni-only" : null
    minimum_protocol_version = var.enable_custom_domain ? "TLSv1.2_2021" : null
  }

  lifecycle {
    precondition {
      condition     = !var.enable_custom_domain || var.custom_domain_name != ""
      error_message = "custom_domain_name must be set when enable_custom_domain is true."
    }
  }

}

resource "aws_route53_record" "custom_ipv4" {
  count = var.enable_custom_domain && var.alb_dns_name != "" ? 1 : 0

  zone_id = aws_route53_zone.custom[0].zone_id
  name    = var.custom_domain_name
  type    = "A"

  alias {
    name                   = aws_cloudfront_distribution.edge[0].domain_name
    zone_id                = aws_cloudfront_distribution.edge[0].hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "custom_ipv6" {
  count = var.enable_custom_domain && var.alb_dns_name != "" ? 1 : 0

  zone_id = aws_route53_zone.custom[0].zone_id
  name    = var.custom_domain_name
  type    = "AAAA"

  alias {
    name                   = aws_cloudfront_distribution.edge[0].domain_name
    zone_id                = aws_cloudfront_distribution.edge[0].hosted_zone_id
    evaluate_target_health = false
  }
}
