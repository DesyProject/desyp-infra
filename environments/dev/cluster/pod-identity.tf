data "aws_eks_addon_version" "pod_identity" {
  addon_name         = "eks-pod-identity-agent"
  kubernetes_version = var.kubernetes_version
  most_recent        = false
}

resource "aws_eks_addon" "pod_identity" {
  cluster_name  = aws_eks_cluster.main.name
  addon_name    = "eks-pod-identity-agent"
  addon_version = data.aws_eks_addon_version.pod_identity.version

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.main]
}

data "terraform_remote_state" "storage_test" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/storage-test/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

locals {
  monitoring_service_accounts = {
    loki  = "loki"
    tempo = "tempo"
  }
}

resource "aws_iam_role" "monitoring_s3" {
  for_each = local.monitoring_service_accounts

  name = "${var.cluster_name}-${each.key}-s3-test"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"

    Statement = [{
      Effect = "Allow"

      Principal = {
        Service = "pods.eks.amazonaws.com"
      }

      Action = [
        "sts:AssumeRole",
        "sts:TagSession"
      ]

      Condition = {
        StringEquals = {
          "aws:RequestTag/eks-cluster-name"           = var.cluster_name
          "aws:RequestTag/kubernetes-namespace"       = "monitoring"
          "aws:RequestTag/kubernetes-service-account" = each.value
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "monitoring_s3" {
  for_each = local.monitoring_service_accounts

  name = "${each.key}-test-bucket-access"
  role = aws_iam_role.monitoring_s3[each.key].name

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "ListBucket"
        Effect = "Allow"

        Action = [
          "s3:ListBucket"
        ]

        Resource = [
          data.terraform_remote_state.storage_test.outputs.bucket_arns[each.key]
        ]
      },
      {
        Sid    = "ManageObjects"
        Effect = "Allow"

        Action = concat(
          [
            "s3:GetObject",
            "s3:PutObject",
            "s3:DeleteObject"
          ],
          each.key == "tempo" ? [
            "s3:GetObjectTagging",
            "s3:PutObjectTagging"
          ] : []
        )

        Resource = [
          "${data.terraform_remote_state.storage_test.outputs.bucket_arns[each.key]}/*"
        ]
      }
    ]
  })
}

resource "aws_eks_pod_identity_association" "monitoring_s3" {
  for_each = local.monitoring_service_accounts

  cluster_name    = aws_eks_cluster.main.name
  namespace       = "monitoring"
  service_account = each.value
  role_arn        = aws_iam_role.monitoring_s3[each.key].arn

  depends_on = [
    aws_eks_addon.pod_identity,
    aws_iam_role_policy.monitoring_s3
  ]
}