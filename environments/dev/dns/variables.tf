variable "custom_domain_name" {
  type        = string
  description = "Event API domain registered in the external DNS provider"
  default     = "event-api.desyp.site"

  validation {
    condition     = trimspace(var.custom_domain_name) != ""
    error_message = "custom_domain_name must not be empty."
  }
}
