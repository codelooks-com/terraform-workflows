#!/usr/bin/env bats

@test "an open lock issue is found on any page and other roots stay untouched" {
  cd "$BATS_TEST_TMPDIR"
  SCRIPT=$(yq -r '.jobs.drift.steps[] | select(.id == "lock").with.script' "$BATS_TEST_DIRNAME/../.github/workflows/standard-drift.yaml") node <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const AsyncFunction = (async () => {}).constructor;
const run = new AsyncFunction('context', 'github', 'core', 'require', process.env.SCRIPT);

const title = root => `Terraform state lock stuck: repo (${root})`;
// 100 issues of other roots fill the first page. The wanted one is alone on the second.
const pages = [
  Array.from({length: 100}, (_, i) => ({number: i + 1, title: title(`other-${i + 1}`)})),
  [{number: 101, title: title('wanted')}],
];

async function handle(root, code, plan) {
  Object.assign(process.env, {PLAN_EXIT_CODE: code, ROOT_MODULE: root, ENGINE: 'opentofu'});
  fs.writeFileSync('plan.txt', plan);
  const calls = [], failures = [];
  const record = name => async args => { calls.push([name, args.issue_number ?? args.title, args.state]); };
  const listForRepo = async ({labels, state, page = 1}) => {
    assert.deepEqual([labels, state], ['terraform-lock', 'open']);
    return {data: pages[page - 1] ?? []};
  };
  const github = {
    paginate: async (method, args) => {
      const all = [];
      for (let page = 1; ; page++) {
        const {data} = await method({...args, page});
        all.push(...data);
        if (data.length < args.per_page) return all;
      }
    },
    rest: {
      issues: {listForRepo, createComment: record('comment'), update: record('update'), create: record('create'), createLabel: record('label')},
      actions: {listWorkflowRunsForRepo: async () => ({data: {total_count: 1, workflow_runs: [{id: 7, name: 'Drift'}]}})},
    },
  };
  const context = {repo: {owner: 'org', repo: 'repo'}, runId: 7, serverUrl: 'https://github.example'};
  const core = {setOutput() {}, info() {}, warning() {}, setFailed: message => failures.push(message)};
  await run(context, github, core, require);
  return {calls, failures: failures.length};
}

const locked = `Error: Error acquiring the state lock

Lock Info:
  ID:        01234567-89ab-cdef-0123-456789abcdef
  Created:   2020-01-01 00:00:00.123456789 +0000 UTC
`;
(async () => {
  for (const code of ['0', '2']) {
    assert.deepEqual(await handle('wanted', code, 'No changes.\n'),
      {calls: [['comment', 101, undefined], ['update', 101, 'closed']], failures: 0});
    assert.deepEqual(await handle('absent', code, 'No changes.\n'), {calls: [], failures: 0});
  }
  // A stale lock updates the existing issue and creates one only for a root without it.
  assert.deepEqual(await handle('wanted', '1', locked),
    {calls: [['update', 101, undefined], ['comment', 101, undefined]], failures: 1});
  assert.deepEqual(await handle('absent', '1', locked),
    {calls: [['label', undefined, undefined], ['create', title('absent'), undefined]], failures: 1});
})().catch(error => { console.error(error); process.exit(1); });
JS
}
