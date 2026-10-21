output "bucket_names" {
  description = "Test monitoring bucket names"

  value = {
    for name, bucket in aws_s3_bucket.monitoring_test :
    name => bucket.id
  }
}

output "bucket_arns" {
  description = "Test monitoring bucket ARNs"

  value = {
    for name, bucket in aws_s3_bucket.monitoring_test :
    name => bucket.arn
  }
}