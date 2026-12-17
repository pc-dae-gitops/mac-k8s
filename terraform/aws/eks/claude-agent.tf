# Read-only access to the EKS cluster and its AWS account for the Claude agents, so they can diagnose alerts and
# failures, see the README's Claude agent section. The role can describe, list and read the metadata of the account's
# resources, and view the cluster's Kubernetes resources except Secrets. It can't change anything, and it can't read the
# Terraform state, which has the outputs and e.g. database passwords, or other secret values.
# - On the kind cluster, bin/aws-creds.sh assumes it with the identity tofu-controller runs as, every time it refreshes
#   the aws-credentials secret, and writes the role's credentials, which last an hour, to Vault at
#   <prefix>claude-agent-aws-read. The arc-runners chart's targetReader mounts them in the agent's runner pods
# - On the EKS cluster, the claude-runner-sa service account in each of claude_agent_namespaces gets it through EKS Pod
#   Identity, without keys

locals {
  claude_agent_role_name  = "${var.cluster_name}-claude-agent-read"
  claude_agent_namespaces = toset([for n in split(",", var.claude_agent_namespaces) : trimspace(n) if trimspace(n) != ""])
  # The role tofu-controller's credentials are a session of, e.g. the AWS SSO role, written by bin/aws-creds.sh. Its ARN
  # in a session's context may have a path, e.g. aws-reserved/sso.amazonaws.com/, so either form is matched. When the
  # credentials are an IAM user's, the user's ARN
  creator_principal_arns = data.aws_iam_session_context.current.issuer_name != "" ? [
    "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${data.aws_iam_session_context.current.issuer_name}",
    "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/*/${data.aws_iam_session_context.current.issuer_name}",
  ] : [data.aws_iam_session_context.current.issuer_arn]
}

data "aws_caller_identity" "current" {}

data "aws_iam_session_context" "current" {
  arn = data.aws_caller_identity.current.arn
}

resource "aws_iam_role" "claude_agent_read" {
  name = local.claude_agent_role_name
  # Role chaining, assuming it with role credentials, limits a session to an hour anyway
  max_session_duration = 3600
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "sts:AssumeRole"
        Condition = { ArnLike = { "aws:PrincipalArn" = local.creator_principal_arns } }
      },
      {
        Effect    = "Allow"
        Principal = { Service = "pods.eks.amazonaws.com" }
        Action    = ["sts:AssumeRole", "sts:TagSession"]
      },
    ]
  })
}

# Lists and describes most services' resources, without reading their data
resource "aws_iam_role_policy_attachment" "claude_agent_read" {
  role       = aws_iam_role.claude_agent_read.name
  policy_arn = "arn:aws:iam::aws:policy/job-function/ViewOnlyAccess"
}

# The describe, list and metadata calls diagnosis needs that ViewOnlyAccess hasn't got, and explicit denies for the
# secret values. Not ReadOnlyAccess, it allows s3:GetObject on the Terraform state bucket, ssm:GetParameter* and
# kms:Decrypt
resource "aws_iam_role_policy" "claude_agent_read" {
  name = "diagnose"
  role = aws_iam_role.claude_agent_read.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Diagnose"
        Effect = "Allow"
        Action = [
          "autoscaling:Describe*",
          "cloudwatch:Describe*",
          "cloudwatch:GetMetricData",
          "cloudwatch:GetMetricStatistics",
          "cloudwatch:ListMetrics",
          "ec2:Describe*",
          "eks:Describe*",
          "eks:List*",
          "elasticloadbalancing:Describe*",
          "iam:GetInstanceProfile",
          "iam:GetPolicy",
          "iam:GetPolicyVersion",
          "iam:GetRole",
          "iam:GetRolePolicy",
          "iam:List*",
          "logs:Describe*",
          "logs:FilterLogEvents",
          "logs:GetLogEvents",
          "logs:GetQueryResults",
          "logs:StartQuery",
          "rds:Describe*",
          "rds:ListTagsForResource",
          "route53:Get*",
          "route53:List*",
          "s3:GetBucketLocation",
          "s3:ListAllMyBuckets",
          "ssm:DescribeAssociation*",
          "ssm:DescribeInstanceInformation",
          "ssm:ListAssociations",
          "ssm:ListCommandInvocations",
          "ssm:ListDocuments",
          "sts:GetCallerIdentity",
          "tag:GetResources",
        ]
        Resource = "*"
      },
      {
        Sid      = "NoTerraformState"
        Effect   = "Deny"
        Action   = ["s3:GetObject*"]
        Resource = "arn:aws:s3:::${var.tf_state_bucket}/*"
      },
      {
        Sid    = "NoSecrets"
        Effect = "Deny"
        Action = [
          "ec2:GetPasswordData",
          "kms:Decrypt",
          "secretsmanager:GetSecretValue",
          "ssm:GetParameter*",
        ]
        Resource = "*"
      },
    ]
  })
}

# View the cluster's Kubernetes resources, except Secrets
resource "aws_eks_access_entry" "claude_agent_read" {
  cluster_name  = module.eks.cluster_name
  principal_arn = aws_iam_role.claude_agent_read.arn
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "claude_agent_read" {
  cluster_name  = module.eks.cluster_name
  principal_arn = aws_iam_role.claude_agent_read.arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
  access_scope {
    type = "cluster"
  }
  depends_on = [aws_eks_access_entry.claude_agent_read]
}

# The Claude agents' runner pods on the EKS cluster, the aws-claude-* runner scale sets, get the role without keys. The
# namespaces needn't exist yet
resource "aws_eks_pod_identity_association" "claude_agent_read" {
  for_each        = local.claude_agent_namespaces
  cluster_name    = module.eks.cluster_name
  namespace       = each.value
  service_account = "claude-runner-sa"
  role_arn        = aws_iam_role.claude_agent_read.arn
}
