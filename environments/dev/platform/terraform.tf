terraform {
  required_version = "~> 1.16.0"

  backend "s3" {
    bucket       = "desyp-tfstate-132568187261"
    key          = "dev/platform/terraform.tfstate"
    region       = "ap-northeast-2"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }

    # incident-bridge 비밀값을 Secrets Manager에서 읽기 위해 사용
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }

    # desyp-test namespace를 Alloy보다 먼저 선언적으로 만들기 위해 사용
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.36, < 4.0"
    }
  }
}