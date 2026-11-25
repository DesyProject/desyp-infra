# 합성 테스트 namespace (Alloy 로그 수집 대상, Alloy Role/RoleBinding 위치)
# - 이전에는 kubectl로 수동 생성 → 새 EKS에서 Alloy 설치가 "namespaces \"desyp-test\" not found"로 실패
# - 기존 클러스터에는 이미 있으므로 최초 1회 import 필요:
#     terraform -chdir=infra/environments/dev/platform import kubernetes_namespace_v1.desyp_test desyp-test
# - platform destroy 시 이 namespace와 그 안의 테스트 앱 리소스도 함께 삭제됨
# - 라벨은 infra/k8s/desyp-test/namespace.yaml과 동일하게 유지
resource "kubernetes_namespace_v1" "desyp_test" {
  metadata {
    name = "desyp-test"

    labels = {
      "app.kubernetes.io/part-of" = "desyp-observability-test"
      "desyp.kr/purpose"          = "synthetic-test"
    }
  }

  lifecycle {
    # kubectl apply가 남기는 last-applied 주석 등은 Terraform이 관리하지 않음
    ignore_changes = [metadata[0].annotations]
  }
}
