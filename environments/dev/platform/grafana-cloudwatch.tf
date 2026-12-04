# Grafana CloudWatch 데이터 소스용 읽기 전용 권한 (EKS Pod Identity)
# - SQS·DynamoDB·MemoryDB·ALB·CloudFront·WAF 지표를 "DesyP 이벤트 서비스" 대시보드에서 조회
# - Grafana ServiceAccount: monitoring/monitoring-grafana (kube-prometheus-stack 기본 이름)
# - Pod Identity는 Pod 생성 시 주입되므로 grafana.podAnnotations로 재시작을 유도(monitoring-values.yaml)
resource "aws_iam_role" "grafana_cloudwatch" {
  name = "${data.terraform_remote_state.cluster.outputs.cluster_name}-grafana-cloudwatch"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"

    Statement = [{
      Effect = "Allow"

      Principal = {
        Service = "pods.eks.amazonaws.com"
      }

      Action = [
        "sts:AssumeRole",
        "sts:TagSession"
      ]

      Condition = {
        StringEquals = {
          "aws:RequestTag/kubernetes-namespace"       = "monitoring"
          "aws:RequestTag/kubernetes-service-account" = "monitoring-grafana"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "grafana_cloudwatch" {
  name = "grafana-cloudwatch-read"
  role = aws_iam_role.grafana_cloudwatch.id

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Sid    = "ReadMetrics"
        Effect = "Allow"

        Action = [
          "cloudwatch:GetMetricData",
          "cloudwatch:GetMetricStatistics",
          "cloudwatch:ListMetrics",
          "cloudwatch:DescribeAlarms",
          "cloudwatch:DescribeAlarmsForMetric",
          "cloudwatch:DescribeAlarmHistory",
          "cloudwatch:GetInsightRuleReport"
        ]

        Resource = "*"
      },
      {
        Sid    = "ResolveDimensions"
        Effect = "Allow"

        Action = [
          "tag:GetResources",
          "ec2:DescribeRegions",
          "ec2:DescribeTags",
          "ec2:DescribeInstances"
        ]

        Resource = "*"
      }
    ]
  })
}

resource "aws_eks_pod_identity_association" "grafana_cloudwatch" {
  cluster_name    = data.terraform_remote_state.cluster.outputs.cluster_name
  namespace       = "monitoring"
  service_account = "monitoring-grafana"
  role_arn        = aws_iam_role.grafana_cloudwatch.arn
}
