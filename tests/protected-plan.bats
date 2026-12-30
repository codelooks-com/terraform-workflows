#!/usr/bin/env bats
# Run the actual workflow steps against an offline root using only the built-in provider.
setup() {
  local workflow=.github/workflows/standard-cd.yaml
  plan=$(yq -r '.jobs.plan.steps[] | select(.name == "Plan with protection").run' "$workflow")
  apply=$(yq -r '.jobs.apply.steps[] | select(.name == "Apply protected plan").run' "$workflow")
  config=$(yq -r '.jobs.plan.steps[] | select(.name == "Plan with protection").env.TF_ENCRYPTION' "$workflow")
  [ "$config" = "$(yq -r 'explode(.) | .jobs.apply.steps[] | select(.name == "Apply protected plan").env.TF_ENCRYPTION' "$workflow")" ]
  export GITHUB_REPOSITORY=owner/repo WORKFLOW_SHA=0123456789012345678901234567890123456789
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
  export TF_ENCRYPTION="$config"
  export PLAN_PASSPHRASE
  PLAN_PASSPHRASE=$(printf 'a%.0s' {1..64})
  export STATE_KEY= POLICY=standard
  export ROOT="$BATS_TEST_TMPDIR" ENGINE=tofu ACTION=apply CONFIRM_DELETE_SHA=
  export GITHUB_EVENT_NAME=push GITHUB_SHA=abc GITHUB_REF=refs/heads/main
  echo 'resource "terraform_data" "sample" { input = "test" }' >"$ROOT/main.tf"
  tofu -chdir="$ROOT" init -backend=false -input=false
}

apply_plan() {
  local created checksum
  created=$(sed -n 's/^created=//p' "$GITHUB_OUTPUT" | tail -1)
  checksum=$(sed -n 's/^checksum=//p' "$GITHUB_OUTPUT" | tail -1)
  CREATED="${CREATED:-$created}" CHECKSUM="${CHECKSUM:-$checksum}" bash -c "$apply"
}

review_plan() {
  run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" =~ confirm_delete_sha=(abc:[0-9a-f]{64}) ]]
  confirmation="${BASH_REMATCH[1]}"
}

@test "encrypted handoff works without migrating state" {
  bash -c "$plan"
  jq -e '.encrypted_data != null' "$ROOT/tfplan"
  PLAN_PASSPHRASE="${PLAN_PASSPHRASE//a/b}" run apply_plan
  [ "$status" -ne 0 ]
  apply_plan
  jq -e '.resources[0].type == "terraform_data"' "$ROOT/terraform.tfstate"
  bash -c "$plan"
}

@test "an empty root has no resource_changes" {
  : >"$ROOT/main.tf"
  bash -c "$plan"
  CONFIRM_DELETE_SHA=obsolete run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no longer match"* ]]
  WORKFLOW_SHA= run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Cannot identify"* ]]
}

@test "no key or destroy mode cannot produce an uploadable plan" {
  for key in "" "short" "${PLAN_PASSPHRASE:1}z"; do
    run env PLAN_PASSPHRASE="$key" bash -c "$plan"
    [ "$status" -ne 0 ]
    [[ "$output" == *"must contain 32 random bytes"* ]]
  done
  run env ENGINE=terraform bash -c "$plan"
  [ "$status" -ne 0 ]
  run env TF_ENCRYPTION= bash -c "$plan"
  [ "$status" -ne 0 ]
  run env ACTION=destroy bash -c "$plan"
  [ "$status" -ne 0 ]
}

@test "replacement, forget and delete each need a fresh confirmation from main" {
  bash -c "$plan"
  apply_plan
  echo 'resource "terraform_data" "sample" { triggers_replace = "new" }' >"$ROOT/main.tf"
  review_plan
  CONFIRM_DELETE_SHA="$confirmation" run bash -c "$plan"
  [ "$status" -ne 0 ]
  export GITHUB_EVENT_NAME=workflow_dispatch CONFIRM_DELETE_SHA="$confirmation"
  GITHUB_REF=refs/heads/other run bash -c "$plan"
  [ "$status" -ne 0 ]
  WORKFLOW_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa run bash -c "$plan"
  [ "$status" -ne 0 ]
  PLAN_PASSPHRASE="${PLAN_PASSPHRASE//a/b}" run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"confirm_delete_sha="* ]]
  GITHUB_SHA=def run bash -c "$plan"
  [ "$status" -ne 0 ]
  bash -c "$plan"
  echo 'removed {
    from = terraform_data.sample
    lifecycle { destroy = false }
  }' >"$ROOT/main.tf"
  review_plan
  export CONFIRM_DELETE_SHA="$confirmation"
  bash -c "$plan"
  : >"$ROOT/main.tf"
  review_plan
  CONFIRM_DELETE_SHA="$confirmation" bash -c "$plan"
}

@test "same revision cannot approve another root, an additional delete or a new object at the same address" {
  echo 'resource "terraform_data" "other" {}' >>"$ROOT/main.tf"
  bash -c "$plan"
  apply_plan
  echo 'resource "terraform_data" "other" {}' >"$ROOT/main.tf"
  review_plan
  export GITHUB_EVENT_NAME=workflow_dispatch CONFIRM_DELETE_SHA="$confirmation"
  bash -c "$plan"
  ROOT="$ROOT/." run bash -c "$plan"
  [ "$status" -ne 0 ]
  : >"$ROOT/main.tf"
  review_plan
  echo 'resource "terraform_data" "other" {}' >"$ROOT/main.tf"
  jq '(.resources[] | select(.name=="sample") | .instances[0].attributes.id)="another-object"' \
    "$ROOT/terraform.tfstate" > "$ROOT/fixture"
  mv "$ROOT/fixture" "$ROOT/terraform.tfstate"
  review_plan
  [[ "$confirmation" != "$CONFIRM_DELETE_SHA" ]]
  [[ "$output" != *'"resource_changes"'* && "$output" != *'"identity"'* ]]
}

@test "expired or modified handoffs stop before apply" {
  bash -c "$plan"
  CREATED=1000000000 run apply_plan
  [ "$status" -ne 0 ]
  [[ "$output" == *"expired plan"* ]]
  echo x >> "$ROOT/tfplan"
  run apply_plan
  [ "$status" -ne 0 ]
  [[ "$output" == *"differs from"* ]]
  [ ! -e "$ROOT/terraform.tfstate" ]
}

@test "protected apply rejects plaintext plans and invalid keys" {
  TF_ENCRYPTION= tofu -chdir="$ROOT" plan -input=false -out=tfplan
  touch "$GITHUB_OUTPUT"
  CREATED=$(date +%s) CHECKSUM=$(sha256sum < "$ROOT/tfplan" | cut -d' ' -f1) run apply_plan
  [ "$status" -ne 0 ]
  [[ "$output" == *"encryption"* || "$output" == *"encrypted"* ]]
  [ ! -e "$ROOT/terraform.tfstate" ]
  bash -c "$plan"
  PLAN_PASSPHRASE=short run apply_plan
  [ "$status" -ne 0 ]
  [[ "$output" == *"must contain 32 random bytes"* ]]
}

@test "existing state guard rejects wrong backend coordinates before planning" {
  export STATE_KEY=fixture SOURCE_BUCKET=source
  mkdir -p "$ROOT/.terraform"
  echo '{"backend":{"type":"s3","config":{"key":"other","bucket":"source"}}}' > "$ROOT/.terraform/terraform.tfstate"
  run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"backup key"* ]]
  TF_WORKSPACE=canary run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"default workspace"* ]]
  echo '{"backend":{"type":"s3","config":{"key":"fixture","bucket":"source"}}}' > "$ROOT/.terraform/terraform.tfstate"
  # Exercise the successful match independently of the real S3 init.
  guard=${plan%%'# Refuse to upload'*}
  guard=${guard%tofu *}
  AWS_ENDPOINT_URL_S3=https://fixture/ bash -c "$guard"
  grep -Fx "endpoint_hash=$(printf %s https://fixture | sha256sum | cut -d' ' -f1)" "$GITHUB_OUTPUT"
}

@test "state-only pilot refuses writes but allows unchanged state" {
  POLICY=state-only run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"only imports and moves"* ]]
  bash -c "$plan"
  apply_plan
  POLICY=state-only bash -c "$plan"
  : >"$ROOT/main.tf"
  POLICY=state-only run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"only imports and moves"* ]]
}

@test "state-only binds imports and moves to a reviewed identity" {
  export GITHUB_EVENT_NAME=workflow_dispatch POLICY=state-only
  cat >"$ROOT/main.tf" <<'HCL'
resource "terraform_data" "sample" {}
import {
  to = terraform_data.sample
  id = "source"
}
HCL
  review_plan
  export CONFIRM_DELETE_SHA="$confirmation"
  sed 's/"source"/"different"/' "$ROOT/main.tf" >"$ROOT/other"
  mv "$ROOT/other" "$ROOT/main.tf"
  review_plan
  [[ "$confirmation" != "$CONFIRM_DELETE_SHA" ]]
  export CONFIRM_DELETE_SHA="$confirmation"
  bash -c "$plan"
  apply_plan
  cat >"$ROOT/main.tf" <<'HCL'
resource "terraform_data" "target" {}
moved {
  from = terraform_data.sample
  to   = terraform_data.target
}
HCL
  review_plan
  export CONFIRM_DELETE_SHA="$confirmation"
  bash -c "$plan"
  apply_plan
  jq -e '.resources[0].name == "target"' "$ROOT/terraform.tfstate"
}

@test "backup and policy inputs must be complete and protected" {
  check=$(yq -r '.jobs.plan.steps[] | select(.name == "Check deployment policy").run' .github/workflows/standard-cd.yaml)
  export HAS_BACKUP=false PROTECTED=false SOURCE_BUCKET= DEST_ENDPOINT=
  bash -e -c "$check"
  STATE_KEY=state run bash -e -c "$check"
  [ "$status" -ne 0 ]
  # A backup source without a state to back up is a mistake.
  HAS_BACKUP=true run bash -e -c "$check"
  [ "$status" -ne 0 ]
  export PROTECTED=true STATE_KEY=state HAS_BACKUP=true SOURCE_BUCKET=tfstate DEST_ENDPOINT=https://fixture
  bash -e -c "$check"
  # The backup runner can hold the values itself. The copy job names any that are missing.
  HAS_BACKUP=false bash -e -c "$check"
  for missing in STATE_KEY SOURCE_BUCKET DEST_ENDPOINT; do
    run env "$missing=" bash -e -c "$check"
    [ "$status" -ne 0 ]
  done
  POLICY=state-only run bash -e -c "$check"
  [ "$status" -ne 0 ]
  POLICY=state-only GITHUB_EVENT_NAME=workflow_dispatch bash -e -c "$check"
}
