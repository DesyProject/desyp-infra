terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    bucket  = "desyp-tfstate-132568187261"
    key     = "dev/external-load-test/terraform.tfstate"
    region  = "ap-northeast-2"
    encrypt = true
  }
}
