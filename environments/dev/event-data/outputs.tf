output "sqs_queue_url" {
  description = "Event entry queue URL"
  value       = aws_sqs_queue.entries.url
}

output "sqs_queue_arn" {
  description = "Event entry queue ARN"
  value       = aws_sqs_queue.entries.arn
}

output "sqs_dlq_url" {
  description = "Event entry dead-letter queue URL"
  value       = aws_sqs_queue.entries_dlq.url
}

output "sqs_dlq_arn" {
  description = "Event entry dead-letter queue ARN"
  value       = aws_sqs_queue.entries_dlq.arn
}

output "dynamodb_table_name" {
  description = "Event entry DynamoDB table name"
  value       = aws_dynamodb_table.entries.name
}

output "dynamodb_table_arn" {
  description = "Event entry DynamoDB table ARN"
  value       = aws_dynamodb_table.entries.arn
}

output "memorydb_cluster_name" {
  description = "MemoryDB cluster name"
  value       = aws_memorydb_cluster.event.name
}

output "memorydb_endpoint" {
  description = "MemoryDB cluster endpoint"
  value       = aws_memorydb_cluster.event.cluster_endpoint[0].address
}

output "memorydb_port" {
  description = "MemoryDB TLS port"
  value       = aws_memorydb_cluster.event.cluster_endpoint[0].port
}

output "memorydb_security_group_id" {
  description = "MemoryDB security group ID"
  value       = aws_security_group.memorydb.id
}

output "memorydb_secret_arn" {
  description = "Secrets Manager ARN containing MemoryDB credentials"
  value       = aws_secretsmanager_secret.memorydb.arn
}
