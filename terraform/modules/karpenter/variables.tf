# Input variables for the karpenter module (see docs/technical-spec.md#terraform-modules).

variable "project" {
  description = "Project name, used in resource names"
  type        = string
  default     = "petclinic"
}

variable "environment" {
  description = "Deployment environment (dev or prod)"
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name Karpenter provisions nodes for"
  type        = string
}

variable "oidc_provider_arn" {
  description = "IAM OIDC provider ARN of the cluster (IRSA)"
  type        = string
}

variable "oidc_provider_url" {
  description = "OIDC issuer host/path, without https://, for the trust policy conditions"
  type        = string
}

variable "node_role_arn" {
  description = "Node IAM role ARN used by Karpenter-launched nodes; the only role the controller may pass"
  type        = string
}

variable "tags" {
  description = "Additional tags"
  type        = map(string)
  default     = {}
}
