resource "helm_release" "tempo" {
  name       = "tempo"
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "tempo"
  version    = "3.1.0"

  namespace = "monitoring"

  values = [
    templatefile("${path.module}/tempo-values.yaml.tftpl", {
      tempo_bucket_name = data.terraform_remote_state.storage_test.outputs.bucket_names["tempo"]
    })
  ]

  wait          = true
  wait_for_jobs = true
  timeout       = 900

  depends_on = [helm_release.monitoring]
}