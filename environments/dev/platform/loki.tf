data "terraform_remote_state" "storage_test" {
  backend = "local"

  config = {
    path = "${path.module}/../storage-test/terraform.tfstate"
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