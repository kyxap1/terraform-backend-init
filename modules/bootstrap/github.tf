provider "github" {
  owner = local.owner
}

#### IAM
# One provider per account, created outside of this module
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

data "aws_region" "current" {}

resource "aws_iam_role" "github" {
  name        = "${local.name}-github"
  description = "Role for GitHub Actions of ${var.repository} in ${var.environment}"
  path        = "/ci/"

  assume_role_policy = data.aws_iam_policy_document.github.json
}

resource "aws_iam_role_policy_attachment" "github_admin" {
  role       = aws_iam_role.github.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_iam_role_policy_attachment" "github_deny" {
  count = var.github_iam_restricted ? 1 : 0

  role       = aws_iam_role.github.name
  policy_arn = aws_iam_policy.deny_dangerous_actions.arn
}

resource "aws_iam_policy" "deny_dangerous_actions" {
  name        = "${local.name}-deny-dangerous-actions"
  description = "Deny dangerous actions for CI/CD role"
  policy      = data.aws_iam_policy_document.deny_dangerous_actions.json
}

data "aws_iam_policy_document" "deny_dangerous_actions" {
  # Account & Organization Management
  statement {
    sid    = "DenyOrgAndAccountChanges"
    effect = "Deny"
    actions = [
      "organizations:LeaveOrganization",
      "organizations:DeleteOrganization",
      "account:CloseAccount",
      "account:DeleteAlternativeContact",
      "account:PutAlternativeContact",
      "billing:*"
    ]
    resources = ["*"]
  }

  # Logging & Audit Protection
  statement {
    sid    = "DenyLoggingTampering"
    effect = "Deny"
    actions = [
      "cloudtrail:DeleteTrail",
      "cloudtrail:StopLogging",
      "cloudtrail:UpdateTrail",
      "s3:PutBucketLogging"
    ]
    resources = ["*"]
  }

  # Security Services Protection
  statement {
    sid    = "DenySecurityServiceDisabling"
    effect = "Deny"
    actions = [
      "guardduty:DeleteDetector",
      "guardduty:DisassociateMembers",
      "config:DeleteDeliveryChannel",
      "config:DeleteConfigurationRecorder",
      "config:StopConfigurationRecorder",
      "securityhub:DisableSecurityHub",
      "securityhub:DeleteHub"
    ]
    resources = ["*"]
  }

  # Networking
  statement {
    sid    = "DenyNetworkPerimeterChanges"
    effect = "Deny"
    actions = [
      "directconnect:*",
      "ec2:CreateVpnConnection",
      "ec2:DeleteVpnGateway"
    ]
    resources = ["*"]
  }

  # IAM Privilege Escalation & Backdoors
  statement {
    sid    = "DenyIAMBackdoors"
    effect = "Deny"
    actions = [
      "iam:CreateAccessKey",
      "iam:CreateLoginProfile",
      "iam:UpdateLoginProfile",
      "iam:CreateUser"
    ]
    resources = ["*"]
  }
}

data "aws_iam_policy_document" "github" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Only jobs of this environment, GitHub limits it to the refs it deploys from
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.repository}:environment:${var.environment}"]
    }
  }
}

#### GITHUB
resource "github_repository_environment" "main" {
  count = var.manage_github ? 1 : 0

  repository  = local.repository_name
  environment = var.environment

  dynamic "deployment_branch_policy" {
    for_each = var.deploy_tags == null ? [] : [var.deploy_tags]
    content {
      protected_branches     = false
      custom_branch_policies = true
    }
  }
}

moved {
  from = github_repository_environment.main
  to   = github_repository_environment.main[0]
}

resource "github_repository_environment_deployment_policy" "tags" {
  count = var.manage_github && var.deploy_tags != null ? 1 : 0

  repository  = local.repository_name
  environment = github_repository_environment.main[0].environment
  tag_pattern = var.deploy_tags
}

resource "github_actions_environment_variable" "main" {
  for_each = var.manage_github ? {
    AWS_ROLE_ARN = aws_iam_role.github.arn
    AWS_REGION   = data.aws_region.current.id
  } : {}

  repository    = local.repository_name
  environment   = github_repository_environment.main[0].environment
  variable_name = each.key
  value         = each.value
}
