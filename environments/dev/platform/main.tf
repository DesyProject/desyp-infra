data "terraform_remote_state" "cluster" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/cluster/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

resource "helm_release" "monitoring" {
  name       = "monitoring"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = "92.3.1"

  namespace        = "monitoring"
  create_namespace = true

  values = [
    file("${path.module}/monitoring-values.yaml"),
  ]

  wait          = true
  wait_for_jobs = true
  timeout       = 900

  # Grafana Pod가 새로 뜰 때 Pod Identity(CloudWatch 읽기)가 이미 연결돼 있어야 함
  depends_on = [aws_eks_pod_identity_association.grafana_cloudwatch]
}