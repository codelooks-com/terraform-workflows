#!/usr/bin/env bats
# Run the actual Init step offline, with stand-in providers from a filesystem mirror.
# init only hashes a provider package and never starts it, so a text file is enough.
setup() {
  platform=$(tofu version -json | jq -r .platform)
  init=$(yq -o json 'explode(.)' .github/workflows/standard-cd.yaml |
    jq -r '.jobs.plan.steps[] | select(.name == "Init").run')
  init="${init//'${{ steps.engine.outputs.bin }}'/tofu}"
  export ROOT="$BATS_TEST_TMPDIR/root" BACKEND_CONFIG=
  export TF_CLI_CONFIG_FILE="$BATS_TEST_TMPDIR/tofurc" TF_CLI_ARGS=-no-color
  unset TF_CLI_ARGS_init
  mkdir "$ROOT"
  lock="$ROOT/.terraform.lock.hcl"

  local mirror="$BATS_TEST_TMPDIR/mirror" name version dir
  for name in alpha beta; do
    for version in 1.0.0 1.1.0; do
      dir="$mirror/example.test/test/$name/$version/$platform"
      mkdir -p "$dir"
      echo "$name $version" >"$dir/terraform-provider-$name"
      chmod +x "$dir/terraform-provider-$name"
    done
  done
  printf 'provider_installation {\n  filesystem_mirror {\n    path = "%s"\n  }\n}\n' "$mirror" >"$TF_CLI_CONFIG_FILE"
}

# require <name>=<constraint>...
require() {
  {
    printf 'terraform {\n  backend "local" {}\n  required_providers {\n'
    for spec in "$@"; do
      printf '    %s = {\n      source  = "example.test/test/%s"\n      version = "%s"\n    }\n' \
        "${spec%%=*}" "${spec%%=*}" "${spec#*=}"
    done
    printf '  }\n}\n'
  } >"$ROOT/main.tf"
}

# What a person runs before committing the lock file.
local_init() {
  tofu -chdir="$ROOT" init -input=false "$@"
  rm -rf "$ROOT/.terraform"
}

workflow_init() {
  bash -e -o pipefail -c "$init"
}

# The step must fail for the lock file and leave it as committed.
refused() {
  local before=absent after=absent
  if [ -f "$lock" ]; then before=$(<"$lock"); fi
  run workflow_init
  if [ -f "$lock" ]; then after=$(<"$lock"); fi
  [ "$status" -ne 0 ]
  [[ "$output" == *"Provider dependency changes detected"* ]]
  [ "$before" = "$after" ]
}

beta_in_state() {
  jq -n '{version: 4, terraform_version: "1.0.0", serial: 1, lineage: "test", outputs: {},
    resources: [{mode: "managed", type: "beta_thing", name: "x",
      provider: "provider[\"example.test/test/beta\"]",
      instances: [{schema_version: 0, attributes: {id: "1"}}]}]}' >"$ROOT/terraform.tfstate"
}

@test "every engine init in the workflows is the same read-only step" {
  local all
  all=$(for name in ci cd drift; do
    yq -o json 'explode(.)' ".github/workflows/standard-$name.yaml" | jq -c --arg name "$name" '
      .jobs | to_entries[] | .key as $job | (.value.steps // [])[] |
      select((.run // "") | test("(outputs\\.bin \\}\\}|tofu|terraform)[^\n]* init( |$)"; "m")) |
      {job: ($name + "/" + $job), name, run}'
  done | jq -s .)
  jq -e '
    map(.job) == ["ci/plan", "cd/plan", "cd/apply", "drift/drift"] and
    all(.[]; .name == "Init" and (.run | contains("init_args=( -lockfile=readonly )"))) and
    (map(.run) | unique | length) == 1' <<<"$all"
}

@test "a matching lock file passes and keeps the locked version when a newer one exists" {
  require alpha=1.0.0
  local_init
  require 'alpha=>= 1.0.0'
  before=$(<"$lock")
  run workflow_init
  [ "$status" -eq 0 ]
  [[ "$output" == *"alpha v1.0.0"* ]]
  [ "$before" = "$(<"$lock")" ]
}

@test "a lock file that lacks a hash of the listed provider passes with a warning" {
  # A packed provider has a zh: hash of the zip as well as the h1: hash init records.
  local dir="$BATS_TEST_TMPDIR/mirror/example.test/test/gamma" zip
  zip="$dir/terraform-provider-gamma_1.0.0_$platform.zip"
  mkdir -p "$dir"
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").writestr("terraform-provider-gamma", "gamma")' "$zip"
  require gamma=1.0.0
  printf 'provider "example.test/test/gamma" {\n  version     = "1.0.0"\n  constraints = "1.0.0"\n  hashes = [\n    "zh:%s",\n  ]\n}\n' \
    "$(sha256sum <"$zip" | cut -d' ' -f1)" >"$lock"
  before=$(<"$lock")
  run workflow_init
  [ "$status" -eq 0 ]
  [[ "$output" == *"Provider lock file not updated"* ]]
  [ "$before" = "$(<"$lock")" ]
}

@test "a missing lock file or an unlisted provider stops init" {
  require alpha=1.0.0
  refused
  local_init
  require alpha=1.0.0 beta=1.0.0
  refused
  local_init
  workflow_init
}

@test "a changed package stops init" {
  require alpha=1.0.0
  local_init
  for file in "$BATS_TEST_TMPDIR"/mirror/example.test/test/alpha/1.0.0/*/*; do echo changed >"$file"; done
  run workflow_init
  [ "$status" -ne 0 ]
}

@test "an upgrade passes once its lock file is committed" {
  require alpha=1.0.0
  local_init
  require alpha=1.1.0
  run workflow_init
  [ "$status" -ne 0 ]
  local_init -upgrade
  run workflow_init
  [ "$status" -eq 0 ]
  [[ "$output" == *"alpha v1.1.0"* ]]
}

@test "a provider can be removed in two steps but not in one" {
  require alpha=1.0.0
  local_init
  only_alpha=$(<"$lock")
  require alpha=1.0.0 beta=1.0.0
  local_init
  beta_in_state

  # Resources go first. Both entries stay, before and after the apply empties the state.
  workflow_init
  rm -rf "$ROOT/terraform.tfstate" "$ROOT/.terraform"
  workflow_init

  # A lock entry on its own is stale once the state no longer needs it.
  require alpha=1.0.0
  rm -rf "$ROOT/.terraform"
  refused
  echo "$only_alpha" >"$lock"
  workflow_init

  # Dropping both entries while the state still holds a resource.
  rm -rf "$ROOT/.terraform"
  beta_in_state
  refused
}

@test "caller init options cannot turn the check off and the existing one still works" {
  require alpha=1.0.0
  local_init
  TF_CLI_ARGS_init=-lockfile=readonly workflow_init
  TF_CLI_ARGS_init=-upgrade run workflow_init
  [ "$status" -ne 0 ]
  rm "$lock"
  TF_CLI_ARGS_init=-lockfile= refused
}

@test "backend settings still reach init and a built-in provider needs no lock file" {
  printf 'terraform {\n  backend "local" {}\n}\nresource "terraform_data" "x" {}\n' >"$ROOT/main.tf"
  BACKEND_CONFIG=$'\n  path=custom.tfstate  \n' workflow_init
  jq -e '.backend.config.path == "custom.tfstate"' "$ROOT/.terraform/terraform.tfstate"
  [ ! -e "$lock" ]
}
