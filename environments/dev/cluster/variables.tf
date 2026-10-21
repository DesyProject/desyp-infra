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

variable "admin_cidr" {
  type        = string
  description = "Public IPv4 CIDR allowed to access the Kubernetes API"
}

variable "node_instance_type" {
  type        = string
  description = "Instance type for development worker nodes"
  default     = "t3.large"
}