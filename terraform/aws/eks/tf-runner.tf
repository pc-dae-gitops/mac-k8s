# AWS access for the tofu-controller runner pods on the EKS cluster, the tf-runner service account in flux-system,
# using EKS Pod Identity, so the Terraform objects deployed to the cluster, e.g. an application's VPC, database and
# VMs, don't need AWS credentials in a secret. Their state is in the same S3 bucket and lock table as this cluster's

resource "aws_iam_role" "tf_runner" {
  name = "${var.cluster_name}-tf-runner"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "tf_runner" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEC2FullAccess",
    "arn:aws:iam::aws:policy/AmazonRDSFullAccess",
  ])
  role       = aws_iam_role.tf_runner.name
  policy_arn = each.value
}

resource "aws_iam_role_policy" "tf_runner" {
  name = "terraform-state"
  role = aws_iam_role.tf_runner.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = "arn:aws:s3:::${var.tf_state_bucket}"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::${var.tf_state_bucket}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["dynamodb:DescribeTable", "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem"]
        Resource = "arn:aws:dynamodb:${var.region}:*:table/${var.tf_lock_table}"
      },
      {
        # e.g. to find the cluster's VPC, to peer an application's VPC with it
        Effect   = "Allow"
        Action   = ["eks:DescribeCluster"]
        Resource = "*"
      },
      {
        # Associate an application's VPC with the ingress domain's private hosted zone, see main.tf
        Effect = "Allow"
        Action = [
          "route53:AssociateVPCWithHostedZone",
          "route53:DisassociateVPCFromHostedZone",
          "route53:GetHostedZone",
        ]
        Resource = aws_route53_zone.ingress.arn
      },
      {
        # Add an application's records to the ingress domain's private hosted zone, e.g. a CNAME for its database, so
        # pods use a known name. The ingress records are added by setup.sh, applications must use other names
        Effect   = "Allow"
        Action   = ["route53:ChangeResourceRecordSets", "route53:ListResourceRecordSets"]
        Resource = aws_route53_zone.ingress.arn
      },
      {
        Effect   = "Allow"
        Action   = ["route53:GetChange", "route53:ListHostedZones", "route53:ListHostedZonesByName", "route53:ListHostedZonesByVPC"]
        Resource = "*"
      },
      {
        # An application's EC2 instance roles and profiles, named <cluster>-ec2-*, e.g. so Systems Manager can manage
        # its VMs, they can only be given the SSM managed instance policy
        Effect = "Allow"
        Action = [
          "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:TagRole", "iam:UntagRole", "iam:ListRolePolicies",
          "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole", "iam:UpdateAssumeRolePolicy",
          "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:GetInstanceProfile", "iam:TagInstanceProfile",
          "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
        ]
        Resource = [
          "arn:aws:iam::*:role/${var.cluster_name}-ec2-*",
          "arn:aws:iam::*:instance-profile/${var.cluster_name}-ec2-*",
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
        Resource = "arn:aws:iam::*:role/${var.cluster_name}-ec2-*"
        Condition = {
          ArnEquals = { "iam:PolicyARN" = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" }
        }
      },
      {
        Effect    = "Allow"
        Action    = ["iam:PassRole"]
        Resource  = "arn:aws:iam::*:role/${var.cluster_name}-ec2-*"
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
    ]
  })
}

# The observability repository's host collector test VMs, otel/host/infra/aws: their instance role and profile, the
# packages bucket and the SSM documents and associations that deploy the collector. Named otel-hosts-<cluster>
resource "aws_iam_role_policy" "tf_runner_otel_hosts" {
  name = "otel-hosts"
  role = aws_iam_role.tf_runner.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:TagRole", "iam:UntagRole", "iam:ListRoleTags",
          "iam:UpdateAssumeRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
          "iam:ListInstanceProfilesForRole", "iam:PutRolePolicy", "iam:GetRolePolicy", "iam:DeleteRolePolicy",
          "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PassRole",
        ]
        Resource = "arn:aws:iam::*:role/otel-hosts-*"
      },
      {
        Effect = "Allow"
        Action = [
          "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:GetInstanceProfile", "iam:TagInstanceProfile",
          "iam:UntagInstanceProfile", "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
        ]
        Resource = "arn:aws:iam::*:instance-profile/otel-hosts-*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:*"]
        Resource = ["arn:aws:s3:::otel-hosts-*", "arn:aws:s3:::otel-hosts-*/*"]
      },
      {
        Effect = "Allow"
        Action = [
          "ssm:CreateDocument", "ssm:UpdateDocument", "ssm:DeleteDocument", "ssm:DescribeDocument", "ssm:GetDocument",
          "ssm:ListDocumentVersions", "ssm:UpdateDocumentDefaultVersion", "ssm:DescribeDocumentPermission",
          "ssm:CreateAssociation", "ssm:UpdateAssociation", "ssm:DeleteAssociation", "ssm:DescribeAssociation",
          "ssm:ListAssociations", "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource", "ssm:ListTagsForResource",
        ]
        Resource = "*"
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "tf_runner" {
  cluster_name    = module.eks.cluster_name
  namespace       = "flux-system"
  service_account = "tf-runner"
  role_arn        = aws_iam_role.tf_runner.arn
}
