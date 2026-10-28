output "vpc_id" {
  description = "VPC ID"
  value       = aws_vpc.main.id
}

output "vpc_cidr_block" {
  description = "VPC CIDR block"
  value       = aws_vpc.main.cidr_block
}

output "public_subnet_id" {
  description = "Public subnet ID kept for compatibility"
  value       = aws_subnet.public.id
}

output "public_subnet_ids" {
  description = "Public subnet IDs in availability zones A and C"
  value = [
    aws_subnet.public.id,
    aws_subnet.public_c.id,
  ]
}

output "private_subnet_ids" {
  description = "Private application subnet IDs for EKS nodes and Pods"
  value = [
    aws_subnet.private_a.id,
    aws_subnet.private_c.id,
  ]
}

output "data_subnet_ids" {
  description = "Private data subnet IDs for MemoryDB"
  value = [
    aws_subnet.data_a.id,
    aws_subnet.data_c.id,
  ]
}

output "private_route_table_id" {
  description = "Private application route table ID"
  value       = aws_route_table.private.id
}

output "data_route_table_id" {
  description = "Private data route table ID"
  value       = aws_route_table.data.id
}

output "gateway_vpc_endpoint_ids" {
  description = "S3 and DynamoDB gateway endpoint IDs"
  value = {
    for service, endpoint in aws_vpc_endpoint.gateway :
    service => endpoint.id
  }
}

output "sqs_vpc_endpoint_id" {
  description = "SQS interface endpoint ID when enabled"
  value       = try(aws_vpc_endpoint.sqs[0].id, null)
}

output "test_security_group_id" {
  description = "Test instance security group ID"
  value       = aws_security_group.test.id
}
