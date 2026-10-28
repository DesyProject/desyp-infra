terraform {
  required_version = ">= 1.16.0, < 2.0.0"

  backend "s3" {
    bucket       = "desyp-tfstate-132568187261"
    key          = "dev/karpenter/terraform.tfstate"
    region       = "ap-northeast-2"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.59, < 7.0"
    }
  }
}
