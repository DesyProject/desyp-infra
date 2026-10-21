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
  }
}