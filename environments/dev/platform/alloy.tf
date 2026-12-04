resource "helm_release" "alloy" {
  name       = "alloy"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "alloy"
  version    = "1.12.1"

  namespace = "monitoring"

  values = [
    file("${path.module}/alloy-values.yaml"),
  ]

  wait    = true
  timeout = 600

  # Alloy chart가 desyp-test에 Role/RoleBinding을 만들므로 namespace가 먼저 있어야 함
  # (삭제 시에는 Alloy가 먼저 지워진 뒤 namespace가 삭제됨)
  depends_on = [
    kubernetes_namespace_v1.desyp_test,
    helm_release.monitoring,
    helm_release.loki,
    helm_release.tempo,
  ]
}
