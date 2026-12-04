# 기존 네트워크의 출력값 읽기
data "terraform_remote_state" "network" {
  backend = "s3"

  config = {
    bucket = "desyp-tfstate-132568187261"
    key    = "dev/network/terraform.tfstate"
    region = "ap-northeast-2"
  }
}

# 현재 AWS 접속 역할 조회
data "aws_caller_identity" "current" {}

data "aws_iam_session_context" "current" {
  arn = data.aws_caller_identity.current.arn
}

# EKS가 사용할 IAM 역할
resource "aws_iam_role" "cluster" {
  name = "${var.cluster_name}-cluster-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "eks.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# EKS 제어 영역
resource "aws_eks_cluster" "main" {
  name     = var.cluster_name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  vpc_config {
    subnet_ids = data.terraform_remote_state.network.outputs.private_subnet_ids

    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = var.admin_cidrs
  }

  depends_on = [
    aws_iam_role_policy_attachment.cluster,
  ]

  tags = {
    Name = var.cluster_name
  }
}

resource "aws_ec2_tag" "cluster_security_group_karpenter_discovery" {
  resource_id = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}

# 실행한 사람 한 명이 아니라 팀원들의 IAM 역할을 모두 관리자로 등록
# (이전에는 apply한 사람의 역할로 교체되어 다른 팀원의 kubectl 권한이 사라질 수 있었음)
resource "aws_eks_access_entry" "admin" {
  for_each = toset(var.admin_principal_arns)

  cluster_name  = aws_eks_cluster.main.name
  principal_arn = each.value
  type          = "STANDARD"
}

# 해당 역할에 Kubernetes 클러스터 관리자 권한 부여
resource "aws_eks_access_policy_association" "admin" {
  for_each = aws_eks_access_entry.admin

  cluster_name  = aws_eks_cluster.main.name
  principal_arn = each.value.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}

# 워커 노드가 사용할 IAM 역할
resource "aws_iam_role" "node" {
  name = "${var.cluster_name}-node-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

# 노드 운영·이미지 다운로드·Pod 네트워크 권한
resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEC2ContainerRegistryPullOnly",
    "AmazonEKS_CNI_Policy",
  ])

  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.value}"
}

# 노드의 디스크·메타데이터 설정
resource "aws_launch_template" "node" {
  name_prefix = "${var.cluster_name}-node-"

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_type           = "gp3"
      volume_size           = 30
      encrypted             = true
      delete_on_termination = true
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  tag_specifications {
    resource_type = "instance"

    tags = {
      Name        = "${var.cluster_name}-worker"
      Project     = "DesyP"
      Environment = "dev"
      ManagedBy   = "Terraform"
    }
  }
}

# EKS Managed Node Group
resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${var.cluster_name}-general"
  node_role_arn   = aws_iam_role.node.arn

  subnet_ids = data.terraform_remote_state.network.outputs.private_subnet_ids

  version        = aws_eks_cluster.main.version
  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = "ON_DEMAND"
  instance_types = [var.node_instance_type]

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  scaling_config {
    desired_size = 2
    min_size     = 2
    max_size     = 3
  }

  update_config {
    max_unavailable = 1
  }

  labels = {
    environment = "dev"
    role        = "general"
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
  ]

  tags = {
    Name = "${var.cluster_name}-general"
  }
}

# EKS 버전과 호환되는 기본 애드온 버전 조회
data "aws_eks_addon_version" "default" {
  for_each = toset([
    "vpc-cni",
    "kube-proxy",
    "coredns",
  ])

  addon_name         = each.value
  kubernetes_version = var.kubernetes_version
  most_recent        = false
}

# 노드 준비 후 기본 애드온을 EKS 관리형으로 전환
resource "aws_eks_addon" "default" {
  for_each = data.aws_eks_addon_version.default

  cluster_name  = aws_eks_cluster.main.name
  addon_name    = each.key
  addon_version = each.value.version

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  configuration_values = each.key == "vpc-cni" ? jsonencode({
    enableNetworkPolicy = "true"
    }) : each.key == "coredns" ? jsonencode({
    replicaCount = 2
    topologySpreadConstraints = [
      {
        maxSkew           = 1
        minDomains        = 2
        topologyKey       = "topology.kubernetes.io/zone"
        whenUnsatisfiable = "DoNotSchedule"
        labelSelector = {
          matchLabels = {
            "k8s-app" = "kube-dns"
          }
        }
        matchLabelKeys = [
          "pod-template-hash"
        ]
      }
    ]
  }) : null

  preserve = true

  depends_on = [
    aws_eks_node_group.main,
  ]
}

# 기존 단일 관리자 등록(SSO AdministratorAccess)을 삭제·재생성 없이 for_each 주소로 이동
moved {
  from = aws_eks_access_entry.admin
  to   = aws_eks_access_entry.admin["arn:aws:iam::132568187261:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AdministratorAccess_866b3f2ecabfeb15"]
}

moved {
  from = aws_eks_access_policy_association.admin
  to   = aws_eks_access_policy_association.admin["arn:aws:iam::132568187261:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AdministratorAccess_866b3f2ecabfeb15"]
}
