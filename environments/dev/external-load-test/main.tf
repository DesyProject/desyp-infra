data "terraform_remote_state" "network" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/network/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "k6" {
  name               = "desyp-dev-external-k6"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.k6.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "k6" {
  name = "desyp-dev-external-k6"
  role = aws_iam_role.k6.name
}

resource "aws_security_group" "k6" {
  name        = "desyp-dev-external-k6"
  description = "Egress-only security group for external k6 workers"
  vpc_id      = data.terraform_remote_state.network.outputs.vpc_id

  tags = {
    Name = "desyp-dev-external-k6"
  }
}

resource "aws_vpc_security_group_egress_rule" "k6_all" {
  security_group_id = aws_security_group.k6.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_instance" "k6" {
  count = var.instance_count

  ami                         = data.aws_ssm_parameter.al2023_ami.value
  instance_type               = var.instance_type
  subnet_id                   = data.terraform_remote_state.network.outputs.public_subnet_ids[count.index % length(data.terraform_remote_state.network.outputs.public_subnet_ids)]
  vpc_security_group_ids      = [aws_security_group.k6.id]
  iam_instance_profile        = aws_iam_instance_profile.k6.name
  associate_public_ip_address = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  user_data = <<-EOT
    #!/usr/bin/env bash
    set -euxo pipefail
    dnf install -y docker
    systemctl enable --now docker
    docker pull grafana/k6:latest
  EOT

  tags = {
    Name    = "desyp-dev-external-k6-${count.index + 1}"
    Project = "desyp"
    Purpose = "external-load-test"
  }

  depends_on = [aws_iam_role_policy_attachment.ssm]
}
