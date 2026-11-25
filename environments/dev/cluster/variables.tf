variable "cluster_name" {
  type        = string
  description = "Name of the development EKS cluster"
  default     = "desyp-dev-eks"
}

variable "kubernetes_version" {
  type        = string
  description = "Kubernetes version for the EKS cluster"
  default     = "1.36"
}

variable "admin_cidrs" {
  type        = list(string)
  description = "Public IPv4 CIDRs (/32 per teammate) allowed to access the Kubernetes API"

  validation {
    condition     = length(var.admin_cidrs) > 0 && alltrue([for c in var.admin_cidrs : can(cidrnetmask(c))])
    error_message = "admin_cidrs must contain at least one valid IPv4 CIDR, e.g. [\"1.2.3.4/32\"]."
  }
}

variable "node_instance_type" {
  type        = string
  description = "Instance type for development worker nodes"
  default     = "t3.large"
}