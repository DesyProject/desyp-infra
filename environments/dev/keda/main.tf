data "terraform_remote_state" "cluster" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/cluster/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

data "terraform_remote_state" "event_data" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/event-data/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

data "aws_iam_policy_document" "pod_identity_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    actions = [
      "sts:AssumeRole",
      "sts:TagSession"
    ]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks-cluster-name"
      values   = [data.terraform_remote_state.cluster.outputs.cluster_name]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-namespace"
      values   = ["keda"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-service-account"
      values   = ["keda-operator"]
    }

  }
}

resource "aws_iam_role" "operator" {
  name               = "desyp-dev-eks-keda-operator"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume_role.json
}

resource "aws_iam_role_policy" "sqs_metrics" {
  name = "sqs-metrics-access"
  role = aws_iam_role.operator.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ReadEventQueueMetrics"
        Effect = "Allow"
        Action = [
          "sqs:GetQueueAttributes",
          "sqs:GetQueueUrl"
        ]
        Resource = data.terraform_remote_state.event_data.outputs.sqs_queue_arn
      }
    ]
  })
}

resource "aws_iam_role_policy" "memorydb_secret" {
  name = "memorydb-secret-read"
  role = aws_iam_role.operator.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ReadMemoryDBCredentials"
        Effect = "Allow"
        Action = [
          "secretsmanager:DescribeSecret",
          "secretsmanager:GetSecretValue"
        ]
        Resource = data.terraform_remote_state.event_data.outputs.memorydb_secret_arn
      }
    ]
  })
}

resource "aws_eks_pod_identity_association" "operator" {
  cluster_name    = data.terraform_remote_state.cluster.outputs.cluster_name
  namespace       = "keda"
  service_account = "keda-operator"
  role_arn        = aws_iam_role.operator.arn

  depends_on = [
    aws_iam_role_policy.sqs_metrics,
    aws_iam_role_policy.memorydb_secret
  ]
}
