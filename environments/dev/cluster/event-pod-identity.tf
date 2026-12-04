data "terraform_remote_state" "event_data" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/event-data/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

locals {
  event_namespace = "event"

  event_service_permissions = {
    event-api = {
      service_account = "event-api"
      statements = [
        {
          Sid    = "ReadMemoryDBCredentials"
          Effect = "Allow"
          Action = [
            "secretsmanager:DescribeSecret",
            "secretsmanager:GetSecretValue",
          ]
          Resource = [
            data.terraform_remote_state.event_data.outputs.memorydb_secret_arn,
          ]
        },
      ]
    }

    relay = {
      service_account = "relay"
      statements = [
        {
          Sid    = "ReadMemoryDBCredentials"
          Effect = "Allow"
          Action = [
            "secretsmanager:DescribeSecret",
            "secretsmanager:GetSecretValue",
          ]
          Resource = [
            data.terraform_remote_state.event_data.outputs.memorydb_secret_arn,
          ]
        },
        {
          Sid    = "SendEntryEvents"
          Effect = "Allow"
          Action = [
            "sqs:GetQueueAttributes",
            "sqs:GetQueueUrl",
            "sqs:SendMessage",
            "sqs:SendMessageBatch",
          ]
          Resource = [
            data.terraform_remote_state.event_data.outputs.sqs_queue_arn,
          ]
        },
      ]
    }

    writer = {
      service_account = "writer"
      statements = [
        {
          Sid    = "ConsumeEntryEvents"
          Effect = "Allow"
          Action = [
            "sqs:ChangeMessageVisibility",
            "sqs:ChangeMessageVisibilityBatch",
            "sqs:DeleteMessage",
            "sqs:DeleteMessageBatch",
            "sqs:GetQueueAttributes",
            "sqs:GetQueueUrl",
            "sqs:ReceiveMessage",
          ]
          Resource = [
            data.terraform_remote_state.event_data.outputs.sqs_queue_arn,
          ]
        },
        {
          Sid    = "WriteEventEntries"
          Effect = "Allow"
          Action = [
            "dynamodb:BatchWriteItem",
            "dynamodb:DescribeTable",
            "dynamodb:PutItem",
          ]
          Resource = [
            data.terraform_remote_state.event_data.outputs.dynamodb_table_arn,
          ]
        },
      ]
    }
  }
}

resource "aws_iam_role" "event_service" {
  for_each = local.event_service_permissions

  name = "${var.cluster_name}-${each.key}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"

    Statement = [{
      Effect = "Allow"

      Principal = {
        Service = "pods.eks.amazonaws.com"
      }

      Action = [
        "sts:AssumeRole",
        "sts:TagSession",
      ]

      Condition = {
        StringEquals = {
          "aws:RequestTag/eks-cluster-name"           = var.cluster_name
          "aws:RequestTag/kubernetes-namespace"       = local.event_namespace
          "aws:RequestTag/kubernetes-service-account" = each.value.service_account
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "event_service" {
  for_each = local.event_service_permissions

  name = "${each.key}-access"
  role = aws_iam_role.event_service[each.key].name

  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = each.value.statements
  })
}

resource "aws_eks_pod_identity_association" "event_service" {
  for_each = local.event_service_permissions

  cluster_name    = aws_eks_cluster.main.name
  namespace       = local.event_namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.event_service[each.key].arn

  depends_on = [
    aws_eks_addon.pod_identity,
    aws_iam_role_policy.event_service,
  ]
}
