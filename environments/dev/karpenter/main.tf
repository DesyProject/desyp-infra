data "terraform_remote_state" "cluster" {
  backend = "s3"

  config = {
    bucket       = "desyp-tfstate-132568187261"
    key          = "dev/cluster/terraform.tfstate"
    region       = "ap-northeast-2"
    encrypt      = true
    use_lockfile = true
  }
}

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.25.0"

  cluster_name = data.terraform_remote_state.cluster.outputs.cluster_name

  namespace       = "kube-system"
  service_account = "karpenter"

  create_pod_identity_association = true
  enable_inline_policy            = true

  # The managed node group remains as stable baseline capacity for system
  # components and the Karpenter controller. Karpenter-created nodes reuse its
  # IAM role and existing EKS access entry.
  create_node_iam_role = false
  node_iam_role_arn    = data.terraform_remote_state.cluster.outputs.node_role_arn
  create_access_entry  = false

  tags = {
    Name = "desyp-dev-karpenter"
  }
}
