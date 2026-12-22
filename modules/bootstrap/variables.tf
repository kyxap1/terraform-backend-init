variable "repository" {
  description = "GitHub repository as owner/name, its workflows in the environment assume the role."
  type        = string

  validation {
    condition     = can(regex("^[^/]+/[^/]+$", var.repository))
    error_message = "The repository must be owner/name."
  }
}

variable "environment" {
  description = "GitHub environment of the workflows, created by this module."
  type        = string
}

variable "deploy_tags" {
  description = "Tag pattern the environment deploys from, any branch or tag when null."
  type        = string
  default     = null
}

variable "manage_github" {
  description = "Creates the GitHub environment and its variables with the github provider. Set to false when they are made by hand, as without a GitHub token."
  type        = bool
  default     = true
}

variable "github_iam_restricted" {
  description = "Enables the IAM Deny policy for dangerous actions on the CI/CD role. Set to false to temporarily bypass restrictions."
  type        = bool
  default     = true
}
