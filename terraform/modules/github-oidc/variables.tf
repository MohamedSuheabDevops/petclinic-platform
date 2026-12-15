variable "project" {
  description = "Project name"
  type        = string
  default     = "petclinic"
}

variable "github_username" {
  description = "GitHub user or organization that owns the APPLICATION repo fork (derived from `git remote get-url origin` of spring-petclinic-microservices)"
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$", var.github_username))
    error_message = "github_username must be a valid GitHub user/org name (no wildcards or slashes)."
  }
}

variable "github_repository" {
  description = "Application repo whose build workflow pushes images. The trust policy is scoped to this repo (not the platform repo)."
  type        = string
  default     = "spring-petclinic-microservices"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+$", var.github_repository))
    error_message = "github_repository must be a plain repo name (no wildcards or slashes)."
  }
}

variable "github_branch" {
  description = "Only workflow runs on this branch may assume the role"
  type        = string
  default     = "main"

  validation {
    condition     = can(regex("^[A-Za-z0-9._/-]+$", var.github_branch))
    error_message = "github_branch must be a plain branch name (no wildcards)."
  }
}

variable "ecr_repository_prefixes" {
  description = "ECR repository name prefixes the role may push to, one per environment (repos are <prefix>/<service>)"
  type        = list(string)
  default     = ["petclinic-dev", "petclinic-prod"]
}

variable "tags" {
  description = "Tags applied to all resources (must include Project, Environment, ManagedBy)"
  type        = map(string)
  default     = {}
}
