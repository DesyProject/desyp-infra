locals {
  storage_types = toset(["loki", "tempo"])
}

# force_destroy = true는 나중에 terraform destroy할 때 저장된 데이터까지 삭제하도록 하는 설정
resource "aws_s3_bucket" "monitoring_test" {
  for_each = local.storage_types

  bucket_prefix = "desyp-dev-bootstrap-test-${each.key}-"
  force_destroy = true

  tags = {
    Name      = "desyp-dev-bootstrap-test-${each.key}"
    Purpose   = "monitoring-bootstrap-test"
    DataClass = "disposable"
  }
}

resource "aws_s3_bucket_public_access_block" "monitoring_test" {
  for_each = aws_s3_bucket.monitoring_test

  bucket = each.value.id

  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "monitoring_test" {
  for_each = aws_s3_bucket.monitoring_test

  bucket = each.value.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}