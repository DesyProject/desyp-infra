# 이벤트 ALB(desyp-dev-event-edge) 접근 로그 버킷
# - 요청 1건마다 시각(마이크로초)·경로·상태 코드가 남음 → 이벤트 뒤 1초 단위 피크를 정확히 계산 (scripts/alb-peak.py)
# - ALB는 5분마다 파일을 올리므로 실시간용이 아님. 실시간 1초 단위는 Prometheus(event-api 1초 수집) 대시보드로 봄
# - 로그 켜기: kubectl annotate ingress event-api-edge (scripts/bootstrap-all.sh 모니터링 단계, README 참고)
# - CloudFront·WAF에서 막힌 요청과 ALB 보안 그룹에서 거절된 연결은 ALB까지 오지 않으므로 여기에 없음
data "aws_caller_identity" "current" {}

locals {
  alb_log_bucket = "desyp-dev-alb-logs-${data.aws_caller_identity.current.account_id}"
  alb_log_prefix = "event-edge"
  # 서울 리전 Elastic Load Balancing 계정 (AWS 문서: Enable access logs for your Application Load Balancer)
  elb_account_ap_northeast_2 = "600734575887"
}

resource "aws_s3_bucket" "alb_logs" {
  bucket = local.alb_log_bucket
  # 클러스터 정리(destroy-all-safe.sh) 때 로그와 함께 지움. 필요하면 그 전에 내려받을 것
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "alb_logs" {
  bucket                  = aws_s3_bucket.alb_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ALB 접근 로그는 SSE-S3만 지원
resource "aws_s3_bucket_server_side_encryption_configuration" "alb_logs" {
  bucket = aws_s3_bucket.alb_logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "alb_logs" {
  bucket = aws_s3_bucket.alb_logs.id
  rule {
    id     = "expire-14d"
    status = "Enabled"
    filter {}
    expiration {
      days = 14
    }
  }
}

resource "aws_s3_bucket_policy" "alb_logs" {
  bucket = aws_s3_bucket.alb_logs.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowElbAccessLogs"
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${local.elb_account_ap_northeast_2}:root" }
      Action    = "s3:PutObject"
      Resource  = "${aws_s3_bucket.alb_logs.arn}/${local.alb_log_prefix}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.alb_logs]
}

output "alb_log_bucket" {
  value = aws_s3_bucket.alb_logs.bucket
}
