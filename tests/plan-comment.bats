#!/usr/bin/env bats

@test "every plan comment names its root, commit and run" {
  cd "$BATS_TEST_TMPDIR"
  STEP=$(yq -o json '.jobs.plan.steps[] | select(.name == "Comment plan on PR")' "$BATS_TEST_DIRNAME/../.github/workflows/standard-ci.yaml") node <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const step = JSON.parse(process.env.STEP);
assert.equal(step.env.ROOT_MODULE, '${{ inputs.root_module_folder_relative_path }}');
assert.equal(step.env.HEAD_SHA, '${{ github.event.pull_request.head.sha }}');
assert.equal(step.env.OUTCOME, '${{ steps.plan.outcome }}');
const AsyncFunction = (async () => {}).constructor;
const run = new AsyncFunction('context', 'github', 'require', step.with.script);

async function comment(root, attempt, plan) {
  Object.assign(process.env, {
    ROOT_MODULE: root, GITHUB_RUN_ATTEMPT: attempt, HEAD_SHA: 'abcdef0123456789abcdef0123456789abcdef01',
    OUTCOME: 'success', ARTIFACT_NAME: 'plan-output', ARTIFACT_URL: 'https://artifact',
  });
  fs.writeFileSync('plan.txt', plan);
  const context = {repo: {owner: 'org', repo: 'repo'}, runId: 7, serverUrl: 'https://github.example',
    actor: 'someone', issue: {number: 3}};
  let posted;
  await run(context, {rest: {issues: {createComment: async args => { posted = args; }}}}, require);
  assert.equal(posted.issue_number, 3);
  return posted.body;
}

const source = (root, attempt) => `\n\nRoot module \`${root}\` at abcdef0, from ` +
  `[run 7, attempt ${attempt}](https://github.example/org/repo/actions/runs/7/attempts/${attempt}).\n\n`;
(async () => {
  const short = 'Plan: 1 to add, 0 to change, 0 to destroy.\n';
  const bodies = [];
  for (const [root, attempt] of [['apps/a', '1'], ['apps/b', '1'], ['apps/a', '2'], ['.', '1']]) {
    const body = await comment(root, attempt, short);
    assert.ok(body.startsWith('#### OpenTofu/Terraform Plan 📖 `success`' + source(root, attempt)), body);
    assert.ok(body.includes('**Plan: 1 to add, 0 to change, 0 to destroy.**'));
    assert.ok(body.endsWith('*Pushed by @someone*'));
    assert.ok(!body.includes('truncated'));
    bodies.push(body);
  }
  assert.equal(new Set(bodies).size, bodies.length);
  const long = await comment('apps/a', '1', 'x\n'.repeat(40000) + short);
  assert.ok(long.includes(source('apps/a', '1')));
  assert.match(long, /Plan output truncated to the last 60,000 characters .* \[`plan-output`\]\(https:\/\/artifact\) artifact of \[this run\]\(https:.*\/attempts\/1\)/);
})().catch(error => { console.error(error); process.exit(1); });
JS
}
