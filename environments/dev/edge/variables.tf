variable "alb_dns_name" {
  type        = string
  description = "DNS name of the Event API ALB; empty while the Ingress is being created"
  default     = ""
}

variable "custom_domain_name" {
  type        = string
  description = "Delegated custom domain, for example event.desyp.site"
  default     = ""
}

variable "enable_custom_domain" {
  type        = bool
  description = "Attach the delegated custom domain and ACM certificate to CloudFront"
  default     = false
}
