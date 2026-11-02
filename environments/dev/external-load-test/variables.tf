variable "instance_count" {
  type        = number
  description = "Number of external k6 workers"
  default     = 3

  validation {
    condition     = var.instance_count >= 1 && var.instance_count <= 10
    error_message = "instance_count must be between 1 and 10."
  }
}

variable "instance_type" {
  type        = string
  description = "EC2 instance type for each k6 worker"
  default     = "c7i.xlarge"
}
