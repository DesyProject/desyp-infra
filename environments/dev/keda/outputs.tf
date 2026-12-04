output "operator_role_arn" {
  description = "IAM role used by the KEDA operator"
  value       = aws_iam_role.operator.arn
}

output "pod_identity_association_id" {
  description = "KEDA operator Pod Identity association ID"
  value       = aws_eks_pod_identity_association.operator.association_id
}
