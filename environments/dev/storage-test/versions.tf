terraform {
  required_version = "~> 1.16.0"

  backend "s3" {
    bucket       = "desyp-tfstate-132568187261"
    key          = "dev/storage-test/terraform.tfstate"
    region       = "ap-northeast-2"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}