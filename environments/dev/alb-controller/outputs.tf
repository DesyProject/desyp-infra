output "role_arn" {
  value = aws_iam_role.controller.arn
}

output "pod_identity_association_id" {
  value = aws_eks_pod_identity_association.controller.association_id
}
