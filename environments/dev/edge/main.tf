data "terraform_remote_state" "network" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/network/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

data "terraform_remote_state" "dns" {
  count   = var.enable_custom_domain ? 1 : 0
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/dns/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

locals {
  custom_domain_name = var.enable_custom_domain ? data.terraform_remote_state.dns[0].outputs.custom_domain_name : ""
  certificate_arn    = var.enable_custom_domain ? data.terraform_remote_state.dns[0].outputs.certificate_arn : ""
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
  security_group_id = aws_security_group.edge_alb.id
  description       = "Event API Pod targets"
  cidr_ipv4         = data.terraform_remote_state.network.outputs.vpc_cidr_block
  ip_protocol       = "tcp"
  from_port         = 8080
  to_port           = 8080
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
  aliases         = var.enable_custom_domain ? [local.custom_domain_name] : []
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
    acm_certificate_arn            = var.enable_custom_domain ? local.certificate_arn : null
    ssl_support_method             = var.enable_custom_domain ? "sni-only" : null
    minimum_protocol_version       = var.enable_custom_domain ? "TLSv1.2_2021" : null
  }

  lifecycle {
    precondition {
      condition = !var.enable_custom_domain || (
        local.custom_domain_name != "" && local.certificate_arn != ""
      )
      error_message = "Apply the dev/dns stack and validate its ACM certificate before enabling the custom domain."
    }

    precondition {
      condition     = !var.enable_custom_domain || var.custom_domain_name == "" || var.custom_domain_name == local.custom_domain_name
      error_message = "custom_domain_name must match the domain stored in the dev/dns Terraform state."
    }
  }

}
