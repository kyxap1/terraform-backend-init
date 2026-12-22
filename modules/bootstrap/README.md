# Bootstrap Module

This module sets up secure CI/CD integration with GitHub Actions using OIDC, eliminating the need for long-lived AWS keys.

## Features

*   **Keyless Auth**: Uses OIDC for secure, short-lived authentication from GitHub Actions.
*   **CI/CD Role**: Provisions an IAM role that only the workflows of one GitHub environment can assume.
*   **Guardrails**: Attaches a "Deny Dangerous Actions" policy to prevent critical account-level destruction (e.g., deleting CloudTrail or the Organization).
*   **Zero-Config**: Creates the GitHub environment with the `AWS_ROLE_ARN` and `AWS_REGION` variables, optionally limited to tags.

## Usage

```hcl
module "ci" {
  source = "./modules/bootstrap"

  repository  = "acme/shop"
  environment = "prod"
  deploy_tags = "v*"
}
```

The account must already have the GitHub OIDC provider, the module only reads it. The `github` provider takes its token from `GITHUB_TOKEN`, which `manage_github = false` does not need. The caller pins the provider versions, the module accepts `aws` 5.57 to 6.x and `github` 6.13 or later 6.x.

## Inputs

| Name | Description | Default |
|------|-------------|---------|
| `repository` | GitHub repository as owner/name | - |
| `environment` | GitHub environment of the workflows | - |
| `deploy_tags` | Tag pattern the environment deploys from, any branch or tag when null | `null` |
| `manage_github` | Create the GitHub environment and its variables, false when they are made by hand | `true` |
| `github_iam_restricted` | Enable dangerous action restrictions | `true` |

## Outputs

| Name | Description |
|------|-------------|
| `role_arn` | IAM role of the GitHub environment |
