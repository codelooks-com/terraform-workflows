#!/usr/bin/env bats

@test "a single queue per state covers both CD jobs and drift" {
  for name in cd drift; do
    yq -o json ".github/workflows/standard-$name.yaml" | jq -e '
      .concurrency == {
        group: "${{ github.repository }}-${{ inputs.root_module_folder_relative_path }}-tfstate",
        queue: "max"
      } and all(.jobs[]; .concurrency == null)'
  done
  yq -o json .github/workflows/standard-ci.yaml | jq -e '
    .concurrency == null and (.jobs.plan.concurrency.group | contains("-ci-"))'
}

@test "credentials stay off lint steps and all actions use immutable revisions" {
  for file in .github/workflows/standard-*.yaml; do
    yq -o json "$file" | jq -e '
      all(.jobs[];
        .env.OP_SERVICE_ACCOUNT_TOKEN == null and
        all(.steps[];
          if .name == "Load 1Password secrets"
          then .env.OP_SERVICE_ACCOUNT_TOKEN == "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"
          else .env.OP_SERVICE_ACCOUNT_TOKEN == null end) and
        all(.steps[] | select(.uses); .uses | test("@[a-f0-9]{40}$")) and
        all(.steps[] | select(.name == "Checkout"); .with["persist-credentials"] == false)
      )'
  done
  yq -o json .github/workflows/standard-ci.yaml | jq -e '
    .jobs.static as $s | .jobs.plan as $p |
    $s.permissions == {"contents":"read"} and $s.environment == null and
    $s["runs-on"] == "ubuntu-latest" and
    ($s.steps | map(.name) | contains(["Format check", "TFLint"])) and
    ($s | tostring | contains("OP_SERVICE_ACCOUNT_TOKEN") | not) and
    ($p.steps | map(.name) | index("TFLint") == null and index("Load 1Password secrets") < index("Init")) and
    $p.needs == "static" and $p.if == "always()" and
    ($p.steps[0].run | contains("exit 1"))'
  [ "$(yq -r '.jobs.plan.steps[0].if' .github/workflows/standard-ci.yaml)" = "always() && needs.static.result != 'success'" ]
}

@test "a manual run or rerun stops on a stale revision before either job loads secrets" {
  file=.github/workflows/standard-cd.yaml
  for job in plan apply; do
    step=$(yq -o json ".jobs.$job.steps" "$file" | jq -ce '
      (map(.name) | index("Check revision on manual runs and reruns") < index("Load 1Password secrets")) as $early |
      .[] | select($early and .name == "Check revision on manual runs and reruns")')
    [ "$(jq -r '.if' <<< "$step")" = "github.event_name == 'workflow_dispatch' || github.run_attempt > 1" ]
    SCRIPT=$(jq -r '.with.script' <<< "$step") node <<'JS'
const assert = require('node:assert/strict');
const AsyncFunction = (async () => {}).constructor;
const check = new AsyncFunction("context", "github", "core", process.env.SCRIPT);
const github = {rest: {repos: {getBranch: async ({branch}) => {
  assert.equal(branch, "main");
  return {data: {commit: {sha: "head"}}};
}}}};
(async () => {
  for (const [ref, sha, expected] of [["main","old",true], ["other","head",true], ["main","head",false]]) {
    let failed = false;
    await check({ref: "refs/heads/" + ref, sha}, github, {setFailed() { failed = true; }});
    assert.equal(failed, expected);
  }
})();
JS
  done
  yq -o json "$file" | jq -e '
    .jobs.apply.steps[0].if == "needs.plan.outputs.attempt != github.run_attempt" and
    (.jobs.plan.steps[] | select(.id == "protected") | .env.WORKFLOW_SHA == "${{ job.workflow_sha }}")'
}

@test "artifact names distinguish repeated invocations and attempts" {
  script=$(yq -r '.jobs.plan.steps[] | select(.id == "artifact").run' .github/workflows/standard-cd.yaml)
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
  ROOT=a-b GITHUB_RUN_ATTEMPT=1 bash -e -o pipefail -c "$script"
  ROOT=a-b GITHUB_RUN_ATTEMPT=1 bash -e -o pipefail -c "$script"
  ROOT=a-b GITHUB_RUN_ATTEMPT=2 bash -e -o pipefail -c "$script"
  [ "$(grep '^name=' "$GITHUB_OUTPUT" | sort -u | wc -l | tr -d ' ')" = 3 ]
}
