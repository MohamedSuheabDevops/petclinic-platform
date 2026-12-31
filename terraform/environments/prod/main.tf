# Root module — networking (VPC) and EKS. Further modules are added by later stories.

locals {
  # Applied to every resource via the provider's default_tags.
  common_tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

data "aws_caller_identity" "current" {}

# Resolves the assumed-role session ARN of the deployer to the underlying IAM role/user ARN,
# which is what EKS access entries require.
data "aws_iam_session_context" "current" {
  arn = data.aws_caller_identity.current.arn
}

module "vpc" {
  source = "../../modules/vpc"

  project             = var.project
  environment         = var.environment
  vpc_cidr            = var.vpc_cidr
  public_subnet_cidrs = var.public_subnet_cidrs
  availability_zones  = var.availability_zones
  tags                = local.common_tags
}

module "eks" {
  source = "../../modules/eks"

  project         = var.project
  environment     = var.environment
  cluster_version = var.eks_cluster_version

  subnet_ids    = module.vpc.public_subnet_ids
  cluster_sg_id = module.vpc.eks_cluster_sg_id
  node_sg_id    = module.vpc.eks_node_sg_id

  cluster_public_access_cidrs = var.eks_public_access_cidrs

  # The deploying principal always gets cluster-admin; extra principals can be added
  # through var.eks_additional_access_entries (see docs for how to add users/roles).
  access_entries = merge(
    {
      deployer = {
        principal_arn = data.aws_iam_session_context.current.issuer_arn
      }
    },
    var.eks_additional_access_entries,
  )

  node_instance_types = ["t4g.small"]
  node_ami_type       = "AL2023_ARM_64_STANDARD"
  node_min_size       = 2
  node_max_size       = 4
  node_desired_size   = 2
  node_disk_size      = 20

  tags = local.common_tags
}

module "rds" {
  source = "../../modules/rds"

  project     = var.project
  environment = var.environment

  subnet_ids        = module.vpc.public_subnet_ids
  security_group_id = module.vpc.rds_sg_id

  # Same sizing as dev (free tier, learning project). In real production: Multi-AZ and a larger class.
  instance_class          = "db.t4g.micro"
  multi_az                = false
  backup_retention_period = 30
  skip_final_snapshot     = false
  deletion_protection     = true # free, and stops an accidental destroy from deleting the database

  secret_recovery_window_in_days = 7
  log_retention_days             = 30

  tags = local.common_tags
}

module "secrets" {
  source = "../../modules/secrets"

  project     = var.project
  environment = var.environment

  # Values come from TF_VAR_* environment variables (or an uncommitted tfvars file).
  openai_api_key             = var.openai_api_key
  config_server_git_username = var.config_server_git_username
  config_server_git_password = var.config_server_git_password

  recovery_window_in_days = 7

  tags = local.common_tags
}

module "karpenter" {
  source = "../../modules/karpenter"

  project     = var.project
  environment = var.environment

  cluster_name      = module.eks.cluster_name
  oidc_provider_arn = module.eks.oidc_provider_arn
  oidc_provider_url = module.eks.oidc_provider_url
  node_role_arn     = module.eks.node_role_arn

  tags = local.common_tags
}

# Monthly cost budget for this environment. The tag filter only matches spend once the
# "Environment" cost allocation tag is activated in the Billing console (account-wide, once).
resource "aws_budgets_budget" "monthly" {
  name         = "${var.project}-${var.environment}-monthly"
  budget_type  = "COST"
  limit_amount = "100"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:Environment$%s", var.environment)]
  }

  dynamic "notification" {
    for_each = [50, 80, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.budget_alert_email]
    }
  }
}
