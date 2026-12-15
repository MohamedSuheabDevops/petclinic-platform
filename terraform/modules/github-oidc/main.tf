# GitHub Actions OIDC federation: the OIDC identity provider plus the CI role that pushes images to ECR.
# No long-lived AWS credentials are used anywhere in CI (docs/technical-spec.md#cicd-pipeline).
#
# The provider is account-wide (one per account for this URL), so instantiate this module once
# (dev environment), not per environment.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  oidc_host = "token.actions.githubusercontent.com"
  role_name = "${var.project}-github-actions-role"

  # The build workflow runs in the APPLICATION repo, so the subject is that repo's main branch.
  # GitHub embeds immutable owner/repo IDs in the sub claim for newer repos
  # (repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:...); match exactly what it issues.
  use_ids = var.github_owner_id != null && var.github_repository_id != null
  repo_ref = local.use_ids ? (
    "${var.github_username}@${var.github_owner_id}/${var.github_repository}@${var.github_repository_id}"
  ) : "${var.github_username}/${var.github_repository}"
  subject = "repo:${local.repo_ref}:ref:refs/heads/${var.github_branch}"

  repository_arns = [
    for prefix in var.ecr_repository_prefixes :
    "arn:aws:ecr:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:repository/${prefix}/*"
  ]
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://${local.oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
  # No thumbprint_list: AWS validates GitHub's certificate chain with its trusted CA library
  # (provider >= 5.81 makes the argument optional).

  tags = var.tags
}

data "aws_iam_policy_document" "trust" {
  statement {
    sid     = "GitHubActionsOIDC"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Exact match (StringEquals, no wildcards): only the application repo's main branch.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = [local.subject]
    }
  }
}

resource "aws_iam_role" "github_actions" {
  name                 = local.role_name
  description          = "GitHub Actions (${var.github_username}/${var.github_repository}@${var.github_branch}) image push to ECR"
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = 3600

  tags = var.tags
}

data "aws_iam_policy_document" "ecr_push" {
  # GetAuthorizationToken does not support resource-level permissions (AWS requires "*").
  statement {
    sid       = "EcrAuthToken"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Push only: layer upload + PutImage, scoped to the project's repositories.
  # BatchGetImage and DescribeImages are read-only manifest/metadata access that `docker push` uses around
  # PutImage (BatchGetImage was AccessDenied in CloudTrail); limited to the same repositories.
  statement {
    sid    = "EcrPush"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:DescribeImages",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
    ]
    resources = local.repository_arns
  }
}

resource "aws_iam_role_policy" "ecr_push" {
  name   = "${local.role_name}-ecr-push"
  role   = aws_iam_role.github_actions.id
  policy = data.aws_iam_policy_document.ecr_push.json
}
