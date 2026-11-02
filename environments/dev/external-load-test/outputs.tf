output "instance_ids" {
  value = aws_instance.k6[*].id
}

output "public_ips" {
  value = aws_instance.k6[*].public_ip
}

output "public_ipv4_cidrs" {
  value = [for instance in aws_instance.k6 : "${instance.public_ip}/32"]
}

output "instance_type" {
  value = var.instance_type
}
