variable "cluster_name" {
  type        = string
  description = "EKS cluster name used for Karpenter subnet discovery"
  default     = "desyp-dev-eks"
}

variable "enable_nat_gateway" {
  type        = bool
  description = "Create one NAT gateway and a shared private internet route"
  default     = false
}

variable "enable_gateway_endpoints" {
  type        = bool
  description = "Create the free S3 and DynamoDB gateway endpoints"
  default     = true
}

variable "enable_sqs_vpc_endpoint" {
  type        = bool
  description = "Create the billable SQS interface endpoint in both application subnets"
  default     = false
}
