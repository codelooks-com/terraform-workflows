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
    yq -o json 'explode(.)' "$file" | jq -e '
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

@test "the CI and CD plan guards stop before checkout or artifact upload" {
  for workflow in ci cd; do
    if [ "$workflow" = ci ]; then
      name="Require a pull request from this repository"
    else
      name="Require a protected plan or an explicit choice"
    fi
    step=$(yq -o json '.jobs.plan.steps' ".github/workflows/standard-$workflow.yaml" |
      jq -ce --arg name "$name" '
        . as $steps | map(.name) |
        index($name) as $guard |
        select($guard != null and $guard < index("Checkout") and
          all($steps[:$guard][]; (.uses // "" | test("^actions/(checkout|upload-artifact)@") | not))) |
        $steps[$guard] | select(.["continue-on-error"] != true)')
    [ "$(jq -r '.shell' <<< "$step")" = bash ]
    run bash -e -o pipefail -c "$(jq -r '.run' <<< "$step")"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::"* ]]
  done
}

@test "CI chooses the plan runner and checks the pull request head together" {
  PLAN=$(yq -o json '.jobs.plan' .github/workflows/standard-ci.yaml) node <<'JS'
const assert = require('node:assert/strict');
const plan = JSON.parse(process.env.PLAN);
const guard = plan.steps.find(s => s.name === 'Require a pull request from this repository');
const expression = text => new Function('github', 'inputs',
  'return ' + text.replace('github.event.pull_request.head.repo.full_name',
    'github.event.pull_request?.head?.repo?.full_name'));
const runner = expression(plan['runs-on'].slice(3, -2));
const refuse = expression(guard.if);
for (const [event_name, pull_request, blocked] of [
  ['pull_request', {head: {repo: {full_name: 'org/repo'}}}, false],
  ['pull_request', {head: {repo: {full_name: 'other/repo'}}}, true],
  ['pull_request', {head: {repo: null}}, true],
  ['workflow_dispatch', undefined, false],
  ['push', undefined, false],
]) {
  const github = {event_name, event: {pull_request}, repository: 'org/repo'};
  assert.equal(runner(github, {runner: 'caller'}), blocked ? 'ubuntu-latest' : 'caller');
  assert.equal(Boolean(refuse(github)), blocked);
}
JS
}

@test "CD requires explicit consent only for an unprotected plan" {
  file=.github/workflows/standard-cd.yaml
  yq -o json '.on.workflow_call.inputs' "$file" | jq -e '
    all(.protect_plan, .allow_unprotected_plan; .type == "boolean" and .default == false)'
  GUARD=$(yq -r '.jobs.plan.steps[] | select(.name == "Require a protected plan or an explicit choice").if' "$file") node <<'JS'
const assert = require('node:assert/strict');
const refuse = new Function('inputs', 'return ' + process.env.GUARD);
for (const [protect_plan, allow_unprotected_plan, blocked] of [
  [false, false, true], [false, true, false], [true, false, false], [true, true, false],
]) {
  assert.equal(refuse({protect_plan, allow_unprotected_plan}), blocked);
}
JS
}

@test "a manual run or rerun stops on a stale revision before either job loads secrets" {
  file=.github/workflows/standard-cd.yaml
  for job in plan apply; do
    step=$(yq -o json "explode(.) | .jobs.$job.steps" "$file" | jq -ce '
      (map(.name) | index("Check revision on manual runs and reruns") < index("Load 1Password secrets")) as $early |
      .[] | select($early and .name == "Check revision on manual runs and reruns")')
    [ "$(jq -r '.if' <<< "$step")" = "github.event_name == 'workflow_dispatch' || github.run_attempt > 1" ]
    [ "$(jq -r '.env.ALLOW_OTHER_REFS' <<< "$step")" = '${{ inputs.allow_other_refs }}' ]
    SCRIPT=$(jq -r '.with.script' <<< "$step") node <<'JS'
const assert = require('node:assert/strict');
const AsyncFunction = (async () => {}).constructor;
const check = new AsyncFunction("context", "github", "core", process.env.SCRIPT);
(async () => {
  for (const allow of ["true", "false"]) {
    process.env.ALLOW_OTHER_REFS = allow;
    for (const ref of ["refs/heads/main", "refs/heads/feature/test", "refs/tags/main", "refs/pull/7/merge"]) {
      const permitted = ref === "refs/heads/main" || (ref === "refs/heads/feature/test" && allow === "true");
      for (const sha of ["head", "old"]) {
        let failed = false, reads = 0;
        const github = {rest: {repos: {getBranch: async ({branch}) => {
          reads++;
          assert.equal("refs/heads/" + branch, ref);
          return {data: {commit: {sha: "head"}}};
        }}}};
        await check({ref, sha}, github, {setFailed() { failed = true; }});
        assert.equal(failed, !permitted || sha !== "head");
        assert.equal(reads, Number(permitted));
      }
    }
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

@test "required check accepts out-of-order arrivals but rejects overlaps, cancellations and omissions" {
  SCRIPT=$(yq -r '.jobs.actionlint.steps[-1].with.script' .github/workflows/actionlint.yaml) node <<'JS'
const assert = require('node:assert/strict');
const check = new (async () => {}).constructor("context", "github", process.env.SCRIPT);
const jobs = [];
for (const [root, start] of [["a 2", 0], ["b 1", 0], ["a 1", 2], ["a 3", 4]]) {
  for (const stage of ["Plan", "Apply"]) {
    jobs.push({name: "Test " + root + " / " + stage, conclusion: "success",
      started_at: new Date(start * 1000).toISOString(), completed_at: new Date((start + 2) * 1000).toISOString()});
  }
}
const run = () => check({}, {request: async () => ({data: {jobs}})});
(async () => {
  await run();
  jobs[4].started_at = jobs[0].started_at;
  await assert.rejects(run, /previous apply/);
  jobs[4].conclusion = "cancelled";
  await assert.rejects(run, /unsuccessful/);
  jobs.splice(4, 1);
  await assert.rejects(run, /unsuccessful/);
})();
JS
}

@test "backups bracket apply and a failed apply still gets a copy" {
  yq -o json 'explode(.)' .github/workflows/standard-cd.yaml | jq -e '
    .jobs as $j |
    $j.prepare.needs == "plan" and $j.prepare.steps == $j.backup.steps and
    $j.apply.needs == ["plan", "prepare"] and
    ($j.apply.if | contains("needs.prepare.result == '\''success'\''")) and
    $j.backup.needs == ["plan", "apply"] and
    ($j.backup.if | startswith("always()") and contains("needs.apply.result == '\''failure'\''"))'
}
