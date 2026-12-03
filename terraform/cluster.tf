variable "public_access_cidrs" {
  description = "IPv4 CIDRs allowed to reach the EKS API and Argo CD NodePort."
  type        = set(string)
  default     = ["109.41.177.127/32"]

  validation {
    condition = length(var.public_access_cidrs) > 0 && alltrue([
      for cidr in var.public_access_cidrs : can(cidrnetmask(cidr)) && !endswith(cidr, "/0")
    ])
    error_message = "Supply at least one approved IPv4 CIDR narrower than /0."
  }
}

locals {
  cluster_name       = "arushi-eks-cluster"
  kubernetes_version = "1.35"
  subnet_ids         = ["subnet-03e32b8fe4836466c", "subnet-0b1f4a71857d2d2a4"]
  admin_arn          = "arn:aws:iam::788353521849:user/eks-admin-cli-arushi"
  argocd_port        = 30043
  tags = {
    arushi-tag1 = "true"
    arushi-tag2 = "true"
  }
}

data "aws_subnet" "selected" {
  for_each = toset(local.subnet_ids)
  id       = each.value
}

resource "aws_iam_role" "cluster" {
  name = "${local.cluster_name}-control-plane"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  for_each   = toset(["AmazonEKSClusterPolicy", "AmazonEKSVPCResourceController"])
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/${each.value}"
}

resource "aws_eks_cluster" "lab" {
  name                          = local.cluster_name
  version                       = local.kubernetes_version
  role_arn                      = aws_iam_role.cluster.arn
  bootstrap_self_managed_addons = false

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  upgrade_policy {
    support_type = "STANDARD"
  }

  vpc_config {
    subnet_ids              = local.subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = var.public_access_cidrs
  }

  lifecycle {
    precondition {
      condition = alltrue([
        for subnet in data.aws_subnet.selected : subnet.vpc_id == "vpc-0b8b2fd8626ed5534"
      ]) && length(toset([for subnet in data.aws_subnet.selected : subnet.availability_zone])) >= 2
      error_message = "Select subnets in at least two Availability Zones in the existing lab VPC."
    }
  }

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

resource "aws_eks_access_entry" "admin" {
  cluster_name  = aws_eks_cluster.lab.name
  principal_arn = local.admin_arn
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "admin" {
  cluster_name  = aws_eks_access_entry.admin.cluster_name
  principal_arn = aws_eks_access_entry.admin.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}

data "aws_eks_addon_version" "core" {
  for_each           = toset(["vpc-cni", "kube-proxy", "coredns"])
  addon_name         = each.key
  kubernetes_version = local.kubernetes_version
}

resource "aws_eks_addon" "vpc_cni" {
  cluster_name  = aws_eks_cluster.lab.name
  addon_name    = "vpc-cni"
  addon_version = data.aws_eks_addon_version.core["vpc-cni"].version
  configuration_values = jsonencode({
    enableWindowsIpam             = "true"
    enableWindowsPrefixDelegation = "false"
  })
}

resource "aws_eks_addon" "core" {
  for_each      = toset(["kube-proxy", "coredns"])
  cluster_name  = aws_eks_cluster.lab.name
  addon_name    = each.key
  addon_version = data.aws_eks_addon_version.core[each.key].version

  configuration_values = each.key == "coredns" ? jsonencode({
    nodeSelector = { "kubernetes.io/os" = "linux" }
  }) : null

  depends_on = [aws_autoscaling_group.worker]
}

output "cluster_name" {
  value = aws_eks_cluster.lab.name
}

output "worker_group_names" {
  value = { for os, group in aws_autoscaling_group.worker : os => group.name }
}
