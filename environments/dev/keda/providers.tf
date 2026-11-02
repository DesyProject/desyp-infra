provider "aws" {
  region = "ap-northeast-2"

  allowed_account_ids = ["132568187261"]

  default_tags {
    tags = {
      Project     = "DesyP"
      Environment = "dev"
      ManagedBy   = "Terraform"
    }
  }
}
