provider "helm" {
  kubernetes = {
    host = data.terraform_remote_state.cluster.outputs.cluster_endpoint

    cluster_ca_certificate = base64decode(
      data.terraform_remote_state.cluster.outputs.cluster_certificate_authority_data
    )

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"

      args = [
        "eks",
        "get-token",
        "--cluster-name",
        data.terraform_remote_state.cluster.outputs.cluster_name,
        "--region",
        "ap-northeast-2",
      ]
    }
  }
}

# helm provider와 같은 EKS 인증 방식 (aws eks get-token)
provider "kubernetes" {
  host = data.terraform_remote_state.cluster.outputs.cluster_endpoint

  cluster_ca_certificate = base64decode(
    data.terraform_remote_state.cluster.outputs.cluster_certificate_authority_data
  )

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"

    args = [
      "eks",
      "get-token",
      "--cluster-name",
      data.terraform_remote_state.cluster.outputs.cluster_name,
      "--region",
      "ap-northeast-2",
    ]
  }
}

# Secrets Manager 조회용 (다른 계정 적용 방지)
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
