data "terraform_remote_state" "cluster" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/cluster/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

data "http" "iam_policy" {
  url = "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.6.2/docs/install/iam_policy.json"

  request_headers = {
    Accept = "application/json"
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
      "sts:TagSession",
    ]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks-cluster-name"
      values   = [data.terraform_remote_state.cluster.outputs.cluster_name]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-namespace"
      values   = ["kube-system"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-service-account"
      values   = ["aws-load-balancer-controller"]
    }
  }
}

resource "aws_iam_policy" "controller" {
  name        = "desyp-dev-aws-load-balancer-controller"
  description = "AWS Load Balancer Controller permissions for desyp dev"
  policy      = data.http.iam_policy.response_body
}

resource "aws_iam_role" "controller" {
  name               = "desyp-dev-eks-aws-load-balancer-controller"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume_role.json
}

resource "aws_iam_role_policy_attachment" "controller" {
  role       = aws_iam_role.controller.name
  policy_arn = aws_iam_policy.controller.arn
}

resource "aws_eks_pod_identity_association" "controller" {
  cluster_name    = data.terraform_remote_state.cluster.outputs.cluster_name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.controller.arn

  depends_on = [aws_iam_role_policy_attachment.controller]
}
