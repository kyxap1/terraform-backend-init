# terraform-backend-init

Initialize Terraform S3 backend with all required AWS resources in a single idempotent script.

## What it does

- Creates a **log bucket** with access logging policies, lifecycle rules, and support for CloudTrail/ALB/NLB/WAF logs.
- Creates a **state bucket** with versioning, object-lock (governance mode), delete protection, and server access logging.
- Provisions a **DynamoDB lock table** for Terraform versions below 1.10 (skipped when native S3 locking is available).
- Downloads **tfvars** from SSM Parameter Store or creates an empty placeholder, with checksum drift detection.
- Detects the current directory relative to the repo root for **state key naming**.
- Supports both CI (`TARGET_ENV`) and local (`AWS_PROFILE`) environment resolution.

## Prerequisites

- `aws` CLI configured with valid credentials
- `terraform` >= 1.0
- `sha256sum`, `jq`

## Usage

```bash
# Local (uses AWS_PROFILE as environment name)
export AWS_PROFILE=staging
export AWS_REGION=us-east-1
./init.sh

# CI (uses TARGET_ENV as environment name)
export TARGET_ENV=production
export AWS_REGION=us-east-1
./init.sh
```

### GitHub Actions

```yaml
- uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
  with:
    terraform_wrapper: false
- uses: OWNER/terraform-backend-init@COMMIT_SHA # v0.0.3
  with:
    target-env: production
    working-directory: terraform
```

For a whole deploy see [Reusable workflow](#reusable-workflow).

### Upload tfvars to SSM

The first run creates the parameter with the value `empty`, which makes `plan` fail. Fill it with the name the script logs as `ssm: checking`, after saving the current value:

```bash
aws ssm put-parameter \
  --name "$NAME" \
  --type "SecureString" \
  --value "$(cat terraform.tfvars)" \
  --overwrite
```

## Resource naming

All resources are scoped by environment name with an 8-char hash suffix:

| Resource | Pattern |
|----------|---------|
| State bucket | `{env}-terraform-state-{suffix}` |
| Log bucket | `{env}-logs-{suffix}` |
| Lock table | `{env}-terraform-lock-{suffix}` |
| SSM parameter | `/{env}/terraform/{dir}` |

`{dir}` is the path inside the repository, so two repositories with Terraform in the same folder share the state in one account. Use a fixed address for several repositories.

### Fixed address

To keep the state address in code, set it in the backend block as quoted strings, one per line:

```hcl
terraform {
  backend "s3" {
    bucket = "acme-terraform-state"
    key    = "shop/api/prod/terraform.tfstate"
    region = "us-east-1"
  }
}
```

The other names then follow the address, so several repositories can share one bucket:

| Resource | Name |
|----------|------|
| Log bucket | `acme-terraform-state-logs` |
| Lock table | `acme-terraform-state-lock` |
| SSM parameter | `/terraform/shop/api/prod` |

With workspaces, set `workspace_key_prefix = "shop/api"` and `key = "terraform.tfstate"`: workspace `dev` gets the state `shop/api/dev/terraform.tfstate` and the parameter `/terraform/shop/api/dev`. Running in the `default` workspace is rejected: its state would be at the bucket root.

The parameter is tagged with the `owner/name` of the `origin` remote. A repository whose key leads to a parameter tagged with another repository stops before touching anything. To hand a path over, change the `repo` tag.

### Moving an existing state

`terraform init -migrate-state` does not support moving out of a `cloud` block. Take the state out by hand:

```bash
terraform state pull >old.tfstate     # with the old backend
# replace the backend block, then
rm -r .terraform
./init.sh
terraform state push old.tfstate
terraform plan                        # must report no changes
```

`old.tfstate` holds secrets in plain text, delete it when the plan is clean.

## AWS profile setup

Create a named profile in `~/.aws/config`:

```ini
[profile internal-staging]
region     = us-east-1
output     = json
sso_session = my-sso

[sso-session my-sso]
sso_start_url   = https://your-org.awsapps.com/start
sso_region      = us-east-1
sso_registration_scopes = sso:account:access
```

Or with static credentials in `~/.aws/credentials`:

```ini
[internal-staging]
aws_access_key_id     = AKIA...
aws_secret_access_key = ...
```

Then use the profile:

```bash
export AWS_PROFILE=internal-staging
aws sts get-caller-identity   # verify access
./init.sh                     # run backend init
```

## Bootstrap module

The `modules/bootstrap/` directory contains a Terraform module for GitHub Actions OIDC integration, called from the Terraform code of each repository:

- Keyless authentication using OIDC (no long-lived AWS keys)
- IAM role with configurable guardrails against dangerous actions, assumed only by the workflows of one GitHub environment
- The GitHub environment with the variables of the [reusable workflow](#reusable-workflow), optionally limited to tags

The account must already have the GitHub OIDC provider. The `github` provider needs a token that can manage the repository environments in `GITHUB_TOKEN`. Without such a token, set `manage_github = false` and create the environment, its tag policy and the `AWS_ROLE_ARN` and `AWS_REGION` variables by hand; the token must then be unset, as the provider still rejects an invalid one.

### Usage

```hcl
module "ci" {
  source = "github.com/OWNER/terraform-backend-init//modules/bootstrap?ref=COMMIT_SHA"

  repository  = "acme/shop"
  environment = terraform.workspace
  deploy_tags = terraform.workspace == "prod" ? "v*" : null
}
```

The first apply runs locally, the workflow has no role before it.

See [modules/bootstrap/README.md](modules/bootstrap/README.md) for full input reference.

## Reusable workflow

[.github/workflows/terraform.yml](.github/workflows/terraform.yml) runs pre-commit, then `init.sh`, `validate`, `plan` and `apply`. Pull requests only plan. [examples/terraform.yml](examples/terraform.yml) calls it.

| Event | Environment |
| --- | --- |
| Pull request to `main` | `dev-environment`, plan only |
| Push to `main` | `dev-environment` |
| Tag `v1.2.3` or `v1.2.3-hotfix1` | `prod-environment`, skipped when `working-directory` has not changed since the previous release |
| Manual run | `environment`, run `prod` from a tag |

An empty `dev-environment` leaves pull requests and pushes without a plan. A failed release is retried by re-running its failed jobs: the next tag skips a release with no new changes.

The caller provides:

- `paths` filters on `push` and `pull_request`, so that other changes do not deploy. GitHub ignores them for tags, the workflow compares releases itself.
- `.terraform-version` in `working-directory`, the Terraform version of the run.
- `workspaces: true` when the backend keeps one state per workspace (`workspace_key_prefix`): the run uses the workspace named after the environment.
- `.pre-commit-config.yaml`, run on all files with `terraform`, `tflint` and `trivy` installed. `skip` lists the hooks CI leaves out, such as `no-commit-to-branch`.
- `prepare` for the steps the plan needs first, such as building Lambda layers. It runs in `working-directory` with AWS access and `TARGET_ENV`.
- A GitHub environment per target with the variables `AWS_ROLE_ARN` and `AWS_REGION`. Limit `prod` to the tags `v*` and trust the role only for `repo:OWNER/REPO:environment:prod`, then only a release can assume it.

## Tests

Both need only Docker:

```bash
./lint.sh        # every pre-commit hook
./tests/run.sh   # init.sh against a local AWS emulator
```

## License

[MIT](LICENSE)
