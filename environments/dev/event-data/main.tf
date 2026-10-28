data "terraform_remote_state" "network" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/network/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

data "aws_subnet" "application" {
  for_each = toset(data.terraform_remote_state.network.outputs.private_subnet_ids)

  id = each.value
}

resource "aws_sqs_queue" "entries_dlq" {
  name                      = "desyp-dev-event-entries-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true

  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.entries.arn]
  })
}

resource "aws_sqs_queue" "entries" {
  name                       = "desyp-dev-event-entries"
  message_retention_seconds  = 86400
  receive_wait_time_seconds  = 20
  visibility_timeout_seconds = 60
  sqs_managed_sse_enabled    = true
}

resource "aws_sqs_queue_redrive_policy" "entries" {
  queue_url = aws_sqs_queue.entries.id

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.entries_dlq.arn
    maxReceiveCount     = 5
  })
}

resource "aws_dynamodb_table" "entries" {
  name         = "desyp-dev-event-entries"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "requestId"

  deletion_protection_enabled = var.dynamodb_deletion_protection_enabled

  attribute {
    name = "requestId"
    type = "S"
  }

  point_in_time_recovery {
    enabled = var.dynamodb_point_in_time_recovery_enabled
  }
}

resource "aws_security_group" "memorydb" {
  name        = "desyp-dev-memorydb"
  description = "Allow TLS connections from EKS application subnets"
  vpc_id      = data.terraform_remote_state.network.outputs.vpc_id

  tags = {
    Name = "desyp-dev-memorydb-sg"
  }
}

resource "aws_vpc_security_group_ingress_rule" "memorydb_from_application" {
  for_each = data.aws_subnet.application

  security_group_id = aws_security_group.memorydb.id
  description       = "MemoryDB TLS from ${each.value.availability_zone} application subnet"
  ip_protocol       = "tcp"
  from_port         = 6379
  to_port           = 6379
  cidr_ipv4         = each.value.cidr_block
}

resource "aws_vpc_security_group_egress_rule" "memorydb" {
  security_group_id = aws_security_group.memorydb.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_memorydb_subnet_group" "event" {
  name       = "desyp-dev-event"
  subnet_ids = data.terraform_remote_state.network.outputs.data_subnet_ids
}

resource "random_password" "memorydb" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "memorydb" {
  name                    = "desyp/dev/event/memorydb"
  recovery_window_in_days = var.secret_recovery_window_in_days
}

resource "aws_secretsmanager_secret_version" "memorydb" {
  secret_id = aws_secretsmanager_secret.memorydb.id
  secret_string = jsonencode({
    username = var.memorydb_username
    password = random_password.memorydb.result
  })
}

resource "aws_memorydb_user" "application" {
  user_name     = var.memorydb_username
  access_string = "on ~event:* &* +@all"

  authentication_mode {
    type      = "password"
    passwords = [random_password.memorydb.result]
  }
}

resource "aws_memorydb_acl" "event" {
  name       = "desyp-dev-event"
  user_names = [aws_memorydb_user.application.user_name]
}

resource "aws_memorydb_cluster" "event" {
  name        = "desyp-dev-event"
  description = "Durable rank issuance and outbox stream"

  engine         = "redis"
  engine_version = "7.1"
  node_type      = var.memorydb_node_type

  num_shards             = 1
  num_replicas_per_shard = 1

  acl_name          = aws_memorydb_acl.event.name
  subnet_group_name = aws_memorydb_subnet_group.event.name
  security_group_ids = [
    aws_security_group.memorydb.id,
  ]

  port                       = 6379
  tls_enabled                = true
  auto_minor_version_upgrade = true
  snapshot_retention_limit   = var.memorydb_snapshot_retention_limit
  maintenance_window         = "sun:18:00-sun:19:00"
}
