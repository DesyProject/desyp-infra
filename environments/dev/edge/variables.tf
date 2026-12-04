variable "alb_dns_name" {
  type        = string
  description = "DNS name of the Event API ALB; empty while the Ingress is being created"
  default     = ""
}

variable "custom_domain_name" {
  type        = string
  description = "Optional compatibility check; the authoritative domain and certificate come from the dev/dns Terraform state"
  default     = ""
}

variable "enable_custom_domain" {
  type        = bool
  description = "Attach the externally managed custom domain and ACM certificate to CloudFront"
  default     = false
}

variable "waf_rate_limit" {
  type        = number
  description = "Maximum requests allowed from one source IP during the WAF five-minute evaluation window"
  default     = 100000

  validation {
    condition     = var.waf_rate_limit >= 100
    error_message = "waf_rate_limit must be at least 100."
  }
}
