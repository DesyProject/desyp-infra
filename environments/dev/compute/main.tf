data "aws_subnet" "public" {
  filter {
    name   = "tag:Name"
    values = ["desyp-dev-public-a"]
  }

  filter {
    name   = "vpc-id"
    values = ["vpc-02a91c307867f2a6f"]
  }
}

data "aws_security_group" "test" {
  name   = "desyp-dev-test"
  vpc_id = data.aws_subnet.public.vpc_id
}

data "aws_ssm_parameter" "amazon_linux" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_instance" "test" {
  ami                    = data.aws_ssm_parameter.amazon_linux.value
  instance_type          = "t3.medium"
  subnet_id              = data.aws_subnet.public.id
  vpc_security_group_ids = [data.aws_security_group.test.id]

  associate_public_ip_address = true

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 20
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name = "desyp-dev-backend"
  }
}