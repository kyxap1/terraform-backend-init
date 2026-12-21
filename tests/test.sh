#!/usr/bin/env bash
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
emulator="$HOME/.aws/emulator/9297"
export AWS_ENDPOINT_URL=https://127.0.0.1:9297 AWS_CA_BUNDLE="$emulator/ca.pem"
export AWS_SHARED_CREDENTIALS_FILE="$emulator/emulator_credentials"
export AWS_EC2_METADATA_DISABLED=true AWS_PAGER="" TF_INPUT=0
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
unset AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE TARGET_ENV TF_WORKSPACE
# CI starts the emulator before this script
[[ -f "$AWS_CA_BUNDLE" ]] || aws-emulator --telemetry off >/tmp/emulator.log 2>&1 &
aws configure set default.s3.addressing_style path
timeout 60 bash -c 'until [[ -f $AWS_CA_BUNDLE ]] && curl -fs --cacert "$AWS_CA_BUNDLE" "$AWS_ENDPOINT_URL/__admin/health"; do sleep 1; done' >/dev/null \
  || { cat /tmp/emulator.log; exit 1; }

out=$(mktemp)
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; cat "$out"; exit 1; }
ok()   { local n="$1"; shift; "$@" >"$out" 2>&1 && pass "$n" || fail "$n"; }
bad()  { local n="$1" want="$2"; shift 2; if "$@" >"$out" 2>&1; then fail "$n"; fi; grep -q "$want" "$out" && pass "$n" || fail "$n"; }
s3()   { aws --region us-east-1 s3api "$@"; }
ssm()  { aws --region us-east-1 ssm "$@"; }

# dir, backend attributes
project() {
  mkdir -p "$1" && cd "$1"
  cat >main.tf <<TF
terraform {
  # bucket = "commented-out"
  backend "s3" {
$2
    use_path_style              = true
    skip_credentials_validation = true
    skip_requesting_account_id  = true
  }
}
variable "x" { default = "none" }
output "x" { value = var.x }
TF
}

root=$(mktemp -d); cd "$root"; git init -q .

retention() { s3 get-object-lock-configuration --bucket "$1" --query ObjectLockConfiguration.Rule.DefaultRetention.Days --output text; }
config()    { jq -r ".backend.config.$1" .terraform/terraform.tfstate; }
param()     { ssm get-parameter --name "$1" --with-decryption --query Parameter.Value --output text; }
owner()     { ssm list-tags-for-resource --resource-type Parameter --resource-id "$1" --query "TagList[?Key=='repo'].Value" --output text; }
is()        { [[ "$2" == "$3" ]] && pass "$1" || { echo "got '$2', want '$3'"; fail "$1"; }; }

# Names derived from the environment
project "$root/derived" ''
bad "an environment is required" "TARGET_ENV" "$src/init.sh"
export TARGET_ENV=Acme-Dev
bad "a region is required" "AWS_REGION" "$src/init.sh"
export AWS_DEFAULT_REGION=us-east-1
suffix=$(echo acme-dev | sha256sum | cut -c-8)
bucket="acme-dev-terraform-state-$suffix"
ok  "derived: first run" "$src/init.sh"
ok  "derived: second run" "$src/init.sh"
is  "derived: bucket" "$(config bucket)" "$bucket"
is  "derived: key" "$(config key)" derived/terraform.tfstate
is  "derived: native locking" "$(config use_lockfile)" true
is  "derived: retention" "$(retention "$bucket")" 30
ok  "derived: log bucket" s3 head-bucket --bucket "acme-dev-logs-$suffix"
is  "derived: SSM placeholder" "$(param /acme-dev/terraform/derived)" empty
bad "derived: the placeholder stops a plan" "Error" terraform plan -var-file acme-dev.tfvars
is  "derived: no owner without a remote" "$(owner /acme-dev/terraform/derived)" ""
git remote add origin git@github.com:acme/shop.git
unset AWS_DEFAULT_REGION

# Address hardcoded in the backend block
project "$root/app" '    bucket = "shared-state"
    key    = "shop/api/prod/terraform.tfstate"
    region = "us-east-1"'
cat >bucket.tf <<TF
# backend "s3" { bucket = "commented-out" }
locals {
  bucket = "not-the-backend"
  key    = "not-the-backend"
}
TF
ok  "fixed: first run" "$src/init.sh"
ok  "fixed: second run" "$src/init.sh"
is  "fixed: bucket" "$(config bucket)" shared-state
is  "fixed: key" "$(config key)" shop/api/prod/terraform.tfstate
is  "fixed: region" "$(config region)" us-east-1
is  "fixed: native locking" "$(config use_lockfile)" true
is  "fixed: versioning" "$(s3 get-bucket-versioning --bucket shared-state --query Status --output text)" Enabled
is  "fixed: policy" "$(s3 get-bucket-policy --bucket shared-state --query Policy --output text | jq '.Statement | length')" 3
is  "fixed: retention" "$(retention shared-state)" 30
is  "fixed: logging" "$(s3 get-bucket-logging --bucket shared-state --query LoggingEnabled.TargetBucket --output text)" shared-state-logs
is  "fixed: SSM placeholder" "$(param /terraform/shop/api/prod)" empty
is  "fixed: SSM owner" "$(owner /terraform/shop/api/prod)" acme/shop
git remote set-url origin https://github.com/acme/other.git
bad "another repository cannot take the path" "belongs to 'acme/shop'" "$src/init.sh"
git remote set-url origin git@github.com:acme/shop.git
bad "fixed: no lock table for native locking" "ResourceNotFound" aws --region us-east-1 dynamodb describe-table --table-name shared-state-lock
ssm put-parameter --name /terraform/shop/api/prod --type SecureString --value 'x = "top-secret"' --overwrite >/dev/null
bad "local tfvars are not overwritten" "differs from SSM" "$src/init.sh"
rm acme-dev.tfvars
ok  "tfvars are downloaded" "$src/init.sh"
! grep -q top-secret "$out" && pass "values are not logged" || fail leak
ok  "apply" terraform apply -auto-approve -var-file acme-dev.tfvars
is  "tfvars are used" "$(terraform output -raw x)" top-secret
ok  "state is at the configured key" s3 head-object --bucket shared-state --key shop/api/prod/terraform.tfstate
versions() { s3 list-object-versions --bucket shared-state --prefix shop/api/prod/terraform.tfstate --query 'Versions[].VersionId' --output text; }
before=$(versions)
rm -r .terraform
ok  "run against an existing state" "$src/init.sh"
is  "existing state is not touched" "$(versions)" "$before"
sed -i 's#shop/api/prod#shop/api/other#' main.tf; rm acme-dev.tfvars
bad "a changed key is noticed" "Backend configuration changed" "$src/init.sh"

project "$root/half" '    bucket = "shared-state"
    region = "us-east-1"'
bad "a bucket without a key is rejected" "both 'bucket' and 'key'" "$src/init.sh"

ssm put-parameter --name /terraform/shop/legacy/prod --type SecureString --value empty >/dev/null
project "$root/legacy" '    bucket = "shared-state"
    key    = "shop/legacy/prod/terraform.tfstate"
    region = "us-east-1"'
ok  "legacy: init" "$src/init.sh"
is  "legacy: an untagged parameter gets an owner" "$(owner /terraform/shop/legacy/prod)" acme/shop

# One block, one state per workspace
export TF_WORKSPACE=dev
project "$root/worker" '    bucket               = "shared-state"
    workspace_key_prefix = "shop/worker"
    key                  = "terraform.tfstate"
    region               = "us-east-1"'
ok  "workspace: init" "$src/init.sh"
is  "workspace: SSM placeholder" "$(param /terraform/shop/worker/dev)" empty
ok  "workspace: apply" terraform apply -auto-approve
ok  "workspace: state path" s3 head-object --bucket shared-state --key shop/worker/dev/terraform.tfstate
worker() { s3 list-object-versions --bucket shared-state --prefix shop/worker/dev/ --query 'Versions[].VersionId' --output text; }
before=$(worker)
rm -r .terraform; export TF_WORKSPACE=prod
ok  "workspace: init a second one" "$src/init.sh"
ok  "workspace: apply in the second one" terraform apply -auto-approve
ok  "workspace: state path of the second one" s3 head-object --bucket shared-state --key shop/worker/prod/terraform.tfstate
rm -r .terraform; export TF_WORKSPACE=dev
ok  "workspace: back to the first one" "$src/init.sh"
is  "workspace: the first state is not touched" "$(worker)" "$before"
export TF_WORKSPACE=qa
ok  "workspace: init a new one over a configured backend" "$src/init.sh"
is  "workspace: the new one is selected" "$(env -u TF_WORKSPACE terraform workspace show)" qa
unset TF_WORKSPACE
rm -r .terraform
bad "workspace: the default one is rejected" "has no directory" "$src/init.sh"

# Move the state of real resources to the new backend
mkdir "$root/example" && cd "$root/example" && cp "$src/tests/example/main.tf" .
ok  "move: init with a local state" terraform init
ok  "move: create the resources" terraform apply -auto-approve
ok  "move: nothing to change before" terraform plan -detailed-exitcode
mv terraform.tfstate "$root/old.tfstate" && rm -r .terraform
cp "$src/tests/example/backend.tf" .
ok  "move: init the new backend" "$src/init.sh"
bad "move: without the state everything would be created again" "4 to add" terraform plan -detailed-exitcode
ok  "move: push the state" terraform state push "$root/old.tfstate"
ok  "move: nothing to change after" terraform plan -detailed-exitcode
jq '.lineage = "unrelated" | .serial = 99' "$root/old.tfstate" >"$root/unrelated.tfstate"
bad "move: an unrelated state cannot replace it" "unrelated state" terraform state push "$root/unrelated.tfstate"
rm -r .terraform && sed -i 's#key .*#key = "terraform.tfstate"\nworkspace_key_prefix = "shop/example"#' backend.tf
export TF_WORKSPACE=dev
ok  "move: init a workspace" "$src/init.sh"
ok  "move: push to a workspace" terraform state push "$root/old.tfstate"
ok  "move: nothing to change in the workspace" terraform plan -detailed-exitcode
unset TF_WORKSPACE

# Terraform < 1.6 has its own endpoint variables and backend options
export PATH="/opt/terraform-old:$PATH"
export AWS_S3_ENDPOINT="$AWS_ENDPOINT_URL" AWS_DYNAMODB_ENDPOINT="$AWS_ENDPOINT_URL" AWS_STS_ENDPOINT="$AWS_ENDPOINT_URL" AWS_IAM_ENDPOINT="$AWS_ENDPOINT_URL"
project "$root/old" '    bucket = "shared-state"
    key    = "shop/old/prod/terraform.tfstate"
    region = "us-east-1"'
sed -i 's/use_path_style /force_path_style /; /skip_requesting_account_id/d' main.tf
ok  "old Terraform: init" "$src/init.sh"
is  "old Terraform: lock table" "$(config dynamodb_table)" shared-state-lock
ok  "old Terraform: apply" terraform apply -auto-approve
aws --region us-east-1 dynamodb scan --table-name shared-state-lock --output json >"$out"
grep -q 'shared-state/shop/old/prod/terraform.tfstate-md5' "$out" && pass "old Terraform: lock table is used" || fail "lock table"

# Environment of a workflow run: event, ref type, ref name, commit, base branch
target() {
  GITHUB_EVENT_NAME="$1" GITHUB_REF_TYPE="$2" GITHUB_REF_NAME="$3" GITHUB_SHA=$(git rev-parse "$4") GITHUB_BASE_REF="${5:-}" \
    DEV_ENV="${DEV_ENV-dev}" PROD_ENV=prod WORKING_DIRECTORY=terraform "$src/target-env.sh"
}
change() { mkdir -p "$(dirname "$1")" && date +%N >>"$1" && git add -A && git -c user.name=test -c user.email=test@example.com commit -qm "$1"; }
mkdir "$root/releases" && cd "$root/releases" && git init -q .
change terraform/main.tf && git tag v1.0.0
is  "target: manual run" "$(MANUAL_ENV=prod target workflow_dispatch branch feature HEAD)" prod
is  "target: pull request to main" "$(target pull_request branch 1/merge HEAD main)" dev
is  "target: pull request elsewhere" "$(target pull_request branch 1/merge HEAD release)" ""
is  "target: push to main" "$(target push branch main HEAD)" dev
is  "target: push elsewhere" "$(target push branch feature HEAD)" ""
is  "target: no dev environment" "$(DEV_ENV="" target push branch main HEAD)" ""
is  "target: first release" "$(target push tag v1.0.0 v1.0.0)" prod
change app/main.py && git tag v1.1.0
is  "target: release without Terraform changes" "$(target push tag v1.1.0 v1.1.0)" ""
change terraform/main.tf && change app/main.py && git tag v1.2.0
is  "target: release with Terraform changes" "$(target push tag v1.2.0 v1.2.0)" prod
change terraform/main.tf && git tag v1.2.0-hotfix1
is  "target: hotfix" "$(target push tag v1.2.0-hotfix1 v1.2.0-hotfix1)" prod
git tag v1.3
is  "target: not a release tag" "$(target push tag v1.3 v1.3)" ""
echo "all passed"
