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
}