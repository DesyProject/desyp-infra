output "controller_role_arn" {
  description = "IAM role used by the Karpenter controller through EKS Pod Identity"
  value       = module.karpenter.iam_role_arn
}

output "interruption_queue_name" {
  description = "SQS queue used by Karpenter for interruption events"
  value       = module.karpenter.queue_name
}

output "node_role_arn" {
  description = "Existing node IAM role reused by Karpenter-created nodes"
  value       = data.terraform_remote_state.cluster.outputs.node_role_arn
}
