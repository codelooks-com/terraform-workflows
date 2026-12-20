#!/usr/bin/env bats
# Run the actual workflow steps against an offline root using only the built-in provider.
setup() {
  local workflow=.github/workflows/standard-cd.yaml
  plan=$(yq -r '.jobs.plan.steps[] | select(.name == "Plan with protection").run' "$workflow")
  apply=$(yq -r '.jobs.apply.steps[] | select(.name == "Apply protected plan").run' "$workflow")
  config=$(yq -r '.jobs.plan.steps[] | select(.name == "Plan with protection").env.TF_ENCRYPTION' "$workflow")
  [ "$config" = "$(yq -r 'explode(.) | .jobs.apply.steps[] | select(.name == "Apply protected plan").env.TF_ENCRYPTION' "$workflow")" ]
  export TF_ENCRYPTION="$config"
  export PLAN_PASSPHRASE
  PLAN_PASSPHRASE=$(printf 'a%.0s' {1..64})
  export ROOT="$BATS_TEST_TMPDIR" ENGINE=tofu ACTION=apply CONFIRM_DELETE_SHA=
  export GITHUB_EVENT_NAME=push GITHUB_SHA=abc GITHUB_REF=refs/heads/main
  echo 'resource "terraform_data" "sample" { input = "test" }' >"$ROOT/main.tf"
  tofu -chdir="$ROOT" init -backend=false -input=false
}

@test "encrypted handoff works without migrating state" {
  bash -c "$plan"
  jq -e '.encrypted_data != null' "$ROOT/tfplan"
  run env PLAN_PASSPHRASE="${PLAN_PASSPHRASE//a/b}" bash -c "$apply"
  [ "$status" -ne 0 ]
  bash -c "$apply"
  jq -e '.resources[0].type == "terraform_data"' "$ROOT/terraform.tfstate"
  bash -c "$plan"
}

@test "an empty root has no resource_changes" {
  : >"$ROOT/main.tf"
  bash -c "$plan"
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

@test "deletes and replacements require a manual main run with the reviewed SHA" {
  bash -c "$plan"
  bash -c "$apply"
  echo 'resource "terraform_data" "sample" { triggers_replace = "new" }' >"$ROOT/main.tf"
  run env CONFIRM_DELETE_SHA=abc bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Review the 1 deletion"* ]]
  GITHUB_EVENT_NAME=workflow_dispatch CONFIRM_DELETE_SHA=abc bash -c "$plan"
  echo 'removed {
    from = terraform_data.sample
    lifecycle { destroy = false }
  }' >"$ROOT/main.tf"
  run bash -c "$plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Review the 1 deletion"* ]]
  GITHUB_EVENT_NAME=workflow_dispatch CONFIRM_DELETE_SHA=abc bash -c "$plan"
  : >"$ROOT/main.tf"
  export GITHUB_EVENT_NAME=workflow_dispatch
  run env CONFIRM_DELETE_SHA=old bash -c "$plan"
  [ "$status" -ne 0 ]
  run env CONFIRM_DELETE_SHA=abc GITHUB_REF=refs/heads/other bash -c "$plan"
  [ "$status" -ne 0 ]
  CONFIRM_DELETE_SHA=abc bash -c "$plan"
}

@test "protected apply rejects plaintext plans and invalid keys" {
  TF_ENCRYPTION= tofu -chdir="$ROOT" plan -input=false -out=tfplan
  run bash -c "$apply"
  [ "$status" -ne 0 ]
  [ ! -e "$ROOT/terraform.tfstate" ]
  bash -c "$plan"
  run env PLAN_PASSPHRASE=short bash -c "$apply"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must contain 32 random bytes"* ]]
}
