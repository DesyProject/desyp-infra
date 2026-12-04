# incident-bridge 비밀값 (Slack 봇 토큰, Claude 예약 작업 Fire URL·토큰)
# - 원본은 AWS Secrets Manager "desyp/dev/incident-bridge"(JSON)에 보관: 클러스터를 지워도 남음
#   (Terraform 밖에서 1회 생성. 코드·Git에는 값이 들어가지 않음)
# - platform apply 때마다 여기서 읽어 monitoring/incident-bridge-secrets로 만든다
# - 주의: 값이 platform state(S3, 암호화)에도 저장됨. state 버킷 접근 권한 = 비밀 접근 권한
variable "incident_bridge_secret_id" {
  type        = string
  description = "Secrets Manager secret holding incident-bridge credentials (JSON)"
  default     = "desyp/dev/incident-bridge"
}

data "aws_secretsmanager_secret_version" "incident_bridge" {
  secret_id = var.incident_bridge_secret_id
}

locals {
  incident_bridge_secret = jsondecode(data.aws_secretsmanager_secret_version.incident_bridge.secret_string)
}

resource "kubernetes_secret_v1" "incident_bridge" {
  metadata {
    name      = "incident-bridge-secrets"
    namespace = "monitoring"

    labels = {
      "app.kubernetes.io/part-of" = "desyp-incident-automation"
    }
  }

  type = "Opaque"

  data = {
    SLACK_BOT_TOKEN         = local.incident_bridge_secret["SLACK_BOT_TOKEN"]
    CLAUDE_ROUTINE_FIRE_URL = local.incident_bridge_secret["CLAUDE_ROUTINE_FIRE_URL"]
    CLAUDE_ROUTINE_TOKEN    = local.incident_bridge_secret["CLAUDE_ROUTINE_TOKEN"]
  }

  # monitoring namespace는 kube-prometheus-stack 설치(create_namespace)로 생김
  depends_on = [helm_release.monitoring]
}
