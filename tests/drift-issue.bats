#!/usr/bin/env bats

@test "only a known decision changes a drift issue" {
  cd "$BATS_TEST_TMPDIR"
  STEP=$(yq -o json '.jobs.drift.steps[] | select(.name == "Manage drift issue")' "$BATS_TEST_DIRNAME/../.github/workflows/standard-drift.yaml") node <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const step = JSON.parse(process.env.STEP);
assert.equal(step.env.ACTION, '${{ steps.decide.outputs.action }}');
// It still runs when an earlier reporting step failed.
assert.equal(step.if, "(success() || failure()) && steps.plan.outputs.exit_code != ''");
const AsyncFunction = (async () => {}).constructor;
const run = new AsyncFunction('context', 'github', 'core', 'require', step.with.script);
fs.writeFileSync('plan.txt', 'Plan: 1 to add, 0 to change, 0 to destroy.\n');

async function handle(action, issues) {
  Object.assign(process.env, {ACTION: action, ROOT_MODULE: '.', ARTIFACT_NAME: 'plan', ARTIFACT_URL: ''});
  const calls = [], failures = [];
  const record = name => async args => { calls.push([name, args.issue_number, args.state ?? args.body.split('\n')[0]]); };
  const github = {
    paginate: async () => issues,
    rest: {issues: {listForRepo() {}, createComment: record('comment'), update: record('update'), create: record('create')}},
  };
  const context = {repo: {owner: 'org', repo: 'repo'}, runId: 7, serverUrl: 'https://github.example', sha: '0123456789'};
  await run(context, github, {setFailed: message => failures.push(message)}, require);
  return {calls, failed: failures.length > 0};
}

const open = [{number: 5, title: 'Terraform drift detected: repo'}];
const drift = '🌱 **Drift detected** on `0123456` (run 7).';
const error = '⚠️ Drift check **errored** on `0123456` (run 7).';
(async () => {
  for (const action of ['', 'unknown', 'None']) {
    for (const issues of [open, []]) assert.deepEqual(await handle(action, issues), {calls: [], failed: true});
  }
  assert.deepEqual(await handle('none', []), {calls: [], failed: false});
  assert.deepEqual(await handle('none', open),
    {calls: [['comment', 5, 'Drift cleared ✅ — closing.'], ['update', 5, 'closed']], failed: false});
  for (const [action, heading] of [['drift', drift], ['error', error]]) {
    assert.deepEqual(await handle(action, []), {calls: [['create', undefined, heading]], failed: false});
    assert.deepEqual(await handle(action, open),
      {calls: [['update', 5, heading], ['comment', 5, `Re-checked: still ${action}.`]], failed: false});
  }
})().catch(error => { console.error(error); process.exit(1); });
JS
}
