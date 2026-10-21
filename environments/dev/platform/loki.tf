data "terraform_remote_state" "storage_test" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/storage-test/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

resource "helm_release" "loki" {
  name       = "loki"
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "loki"
  version    = "18.15.1"

  namespace = "monitoring"

  values = [
    templatefile("${path.module}/loki-values.yaml.tftpl", {
      loki_bucket_name = data.terraform_remote_state.storage_test.outputs.bucket_names["loki"]
    })
  ]

  wait          = true
  wait_for_jobs = true
  timeout       = 900

  depends_on = [helm_release.monitoring]
}