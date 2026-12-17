data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)
  tags = merge({
    Cluster   = var.cluster_name
    ManagedBy = "tofu-controller"
  }, var.owner_email == "" ? {} : { email = var.owner_email })
}

# Public subnets for load balancers and the NAT gateway, private subnets for the nodes. A single NAT gateway keeps
# the cost down, at the expense of resilience to an availability zone failure
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = var.cluster_name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets = [for i, az in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i, az in local.azs : cidrsubnet(var.vpc_cidr, 8, i + 48)]

  enable_nat_gateway = true
  single_nat_gateway = true

  # Subnet discovery for the AWS Load Balancer Controller and in-tree service load balancers
  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  # The public endpoint is only reachable from endpoint_public_access_cidrs, by default this machine's public IP address,
  # see eks_target_env in bin/lib.sh. The nodes and pods use the private endpoint
  endpoint_public_access       = true
  endpoint_public_access_cidrs = [for c in split(",", var.endpoint_public_access_cidrs) : trimspace(c)]
  endpoint_private_access      = true

  # The identity tofu-controller runs as, i.e. the credentials in the aws-credentials secret, is a cluster admin.
  # For AWS SSO credentials that is the SSO role, so anyone using that role can use kubectl
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Nodes can reach each other's pods on any port. The ingress load balancer targets the ingress controller's pods
  # directly, the AWS Load Balancer Controller adds the rules for its traffic
  node_security_group_additional_rules = {
    ingress_self_all = {
      description = "Node to node all ports"
      protocol    = "-1"
      from_port   = 0
      to_port     = 0
      type        = "ingress"
      self        = true
    }
  }

  addons = {
    vpc-cni = {
      before_compute = true
      most_recent    = true
    }
    eks-pod-identity-agent = {
      before_compute = true
      most_recent    = true
    }
    kube-proxy = {
      most_recent = true
    }
    coredns = {
      most_recent = true
    }
    # Persistent volumes, the mac-k8s setup needs a default storage class, e.g. for vault and the Flux source-controller
    aws-ebs-csi-driver = {
      most_recent = true
      pod_identity_association = [{
        role_arn        = aws_iam_role.ebs_csi.arn
        service_account = "ebs-csi-controller-sa"
      }]
      configuration_values = jsonencode({
        defaultStorageClass = {
          enabled = true
        }
      })
    }
    # VolumeSnapshot CRDs and the snapshot-controller. The EBS CSI driver's csi-snapshotter sidecar needs them, without
    # them it logs errors continuously, issue #85. A Deployment, so not before_compute
    snapshot-controller = {
      most_recent = true
    }
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [for t in split(",", var.node_instance_types) : trimspace(t)]
      min_size       = var.node_min_size
      max_size       = var.node_max_size
      desired_size   = var.node_desired_size

      # Pinned, so the nodes aren't replaced each time AWS releases a new AMI, see variables.tf
      ami_release_version            = var.node_ami_release_version != "" ? var.node_ami_release_version : null
      use_latest_ami_release_version = var.node_ami_release_version == ""
    }
  }
}

# EBS CSI driver controller role, assumed via EKS Pod Identity
resource "aws_iam_role" "ebs_csi" {
  name = "${var.cluster_name}-ebs-csi"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# AWS Load Balancer Controller role, assumed via EKS Pod Identity, it creates the ingress controller's network load
# balancer, see local-cluster/core/charts/eks/aws-load-balancer-controller
module "aws_lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                            = "${var.cluster_name}-aws-lbc"
  attach_aws_lb_controller_policy = true

  associations = {
    controller = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

# The ingress load balancer's public IP addresses, one in each availability zone's public subnet. They are kept when
# the load balancer is replaced, so the ingress domain, <first IP address>.sslip.io, doesn't change, see
# eks_ingress_env in bin/lib.sh. The load balancer must be deleted before they are, see bin/eks-teardown.sh
# One per availability zone, as a network load balancer needs an Elastic IP address in each of its subnets, and doesn't
# send traffic to targets, the Traefik pods, in availability zones it isn't in, even with cross zone load balancing
resource "aws_eip" "ingress" {
  count  = var.az_count
  domain = "vpc"
  tags = {
    Name = "${var.cluster_name}-ingress-${count.index}"
  }
}

# Private hosted zone for the ingress domain. In the cluster's VPC, and VPCs associated with the zone, e.g. a peered
# application VPC, the ingress host names resolve to the load balancer's private IP addresses rather than its public
# ones, so the cluster's pods and the application's VMs reach it from their VPC addresses. Elsewhere, e.g. on this
# machine, they resolve to the public IP addresses using sslip.io. Its records are set by setup.sh once the load
# balancer exists, see eks_ingress_private_dns in bin/lib.sh
resource "aws_route53_zone" "ingress" {
  name = "${aws_eip.ingress[0].public_ip}.sslip.io"
  # The records set by setup.sh aren't in the Terraform state
  force_destroy = true

  vpc {
    vpc_id = module.vpc.vpc_id
  }

  # Other VPCs are associated by their own Terraform, using aws_route53_zone_association, with the zone ID in the
  # cluster's tf-config ConfigMap
  lifecycle {
    ignore_changes = [vpc]
  }
}
