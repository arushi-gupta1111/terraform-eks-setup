locals {
  workers = {
    linux = {
      access_type   = "EC2_LINUX"
      instance_type = "t3.medium"
      ami_parameter = "/aws/service/eks/optimized-ami/${local.kubernetes_version}/amazon-linux-2023/x86_64/standard/recommended/image_id"
      template      = "linux.mime.tftpl"
    }
    windows = {
      access_type   = "EC2_WINDOWS"
      instance_type = "t3.large"
      ami_parameter = "/aws/service/ami-windows-latest/Windows_Server-2022-English-Core-EKS_Optimized-${local.kubernetes_version}/image_id"
      template      = "windows.ps1.tftpl"
    }
  }

  worker_policies = {
    linux_worker   = { os = "linux", name = "AmazonEKSWorkerNodePolicy" }
    linux_ecr      = { os = "linux", name = "AmazonEC2ContainerRegistryPullOnly" }
    linux_cni      = { os = "linux", name = "AmazonEKS_CNI_Policy" }
    windows_worker = { os = "windows", name = "AmazonEKSWorkerNodePolicy" }
    windows_ecr    = { os = "windows", name = "AmazonEC2ContainerRegistryPullOnly" }
  }
}

data "aws_ssm_parameter" "ami" {
  for_each = local.workers
  name     = each.value.ami_parameter
}

resource "aws_iam_role" "worker" {
  for_each = local.workers
  name     = "${local.cluster_name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "worker" {
  for_each   = local.worker_policies
  role       = aws_iam_role.worker[each.value.os].name
  policy_arn = "arn:aws:iam::aws:policy/${each.value.name}"
}

resource "aws_iam_instance_profile" "worker" {
  for_each = local.workers
  name     = "${local.cluster_name}-${each.key}"
  role     = aws_iam_role.worker[each.key].name
}

resource "aws_eks_access_entry" "worker" {
  for_each      = local.workers
  cluster_name  = aws_eks_cluster.lab.name
  principal_arn = aws_iam_role.worker[each.key].arn
  type          = each.value.access_type
}

resource "aws_security_group" "argocd_access" {
  name        = "${local.cluster_name}-argocd"
  description = "Approved external sources for Argo CD HTTPS"
  vpc_id      = "vpc-0b8b2fd8626ed5534"
}

resource "aws_vpc_security_group_ingress_rule" "argocd" {
  for_each          = var.public_access_cidrs
  security_group_id = aws_security_group.argocd_access.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = local.argocd_port
  to_port           = local.argocd_port
}

resource "aws_launch_template" "worker" {
  for_each      = local.workers
  name_prefix   = "${local.cluster_name}-${each.key}-"
  image_id      = nonsensitive(data.aws_ssm_parameter.ami[each.key].value)
  instance_type = each.value.instance_type
  user_data = base64encode(templatefile("${path.module}/templates/${each.value.template}", {
    cluster_name = aws_eks_cluster.lab.name
    endpoint     = aws_eks_cluster.lab.endpoint
    ca           = aws_eks_cluster.lab.certificate_authority[0].data
    service_cidr = aws_eks_cluster.lab.kubernetes_network_config[0].service_ipv4_cidr
    dns_ip       = cidrhost(aws_eks_cluster.lab.kubernetes_network_config[0].service_ipv4_cidr, 10)
  }))

  iam_instance_profile {
    name = aws_iam_instance_profile.worker[each.key].name
  }

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  network_interfaces {
    associate_public_ip_address = true
    delete_on_termination       = true
    security_groups = concat(
      [aws_eks_cluster.lab.vpc_config[0].cluster_security_group_id],
      each.key == "linux" ? [aws_security_group.argocd_access.id] : []
    )
  }

  tag_specifications {
    resource_type = "volume"
    tags          = local.tags
  }
}

resource "aws_autoscaling_group" "worker" {
  for_each            = local.workers
  name                = "${local.cluster_name}-${each.key}"
  min_size            = 1
  desired_capacity    = 1
  max_size            = 2
  vpc_zone_identifier = local.subnet_ids

  launch_template {
    id      = aws_launch_template.worker[each.key].id
    version = tostring(aws_launch_template.worker[each.key].latest_version)
  }

  instance_refresh {
    strategy = "Rolling"

    preferences {
      min_healthy_percentage = 100
      max_healthy_percentage = 200
      instance_warmup        = 600
    }
  }

  dynamic "tag" {
    for_each = merge(local.tags, { Name = "${local.cluster_name}-${each.key}" })

    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }
  }

  depends_on = [
    aws_eks_access_entry.worker,
    aws_eks_addon.vpc_cni,
    aws_iam_role_policy_attachment.worker
  ]
}
