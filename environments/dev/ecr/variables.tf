variable "force_delete" {
  type        = bool
  description = "Delete repositories even when they contain images"
  default     = true
}

variable "max_image_count" {
  type        = number
  description = "Maximum number of images retained per repository"
  default     = 10

  validation {
    condition     = var.max_image_count >= 1
    error_message = "max_image_count must be at least 1."
  }
}
