output "vpc_id" {
  description = "VPC ID"
  value       = aws_vpc.main.id
}

output "public_subnet_id" {
  description = "Public subnet ID"
  value       = aws_subnet.public.id
}

output "test_security_group_id" {
  description = "Test instance security group ID"
  value       = aws_security_group.test.id
}

output "public_subnet_ids" {
  description = "Public subnet IDs in availability zones A and C"
  value = [
    aws_subnet.public.id,
    aws_subnet.public_c.id,
  ]
}

output "private_subnet_ids" {
  description = "Private subnet IDs for EKS"
  value = [
    aws_subnet.private_a.id,
    aws_subnet.private_c.id,
  ]
}