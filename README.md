# terraform-workflows

Reusable GitHub Actions workflows for the codelooks Terraform/OpenTofu estate.

## Workflows

One family serves the whole estate — Azure and non-Azure alike:

<!-- markdownlint-disable MD013 -->

| File                  | Purpose                                                                                                                                                                                                                                                                                                                                                                                                                         |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `standard-ci.yaml`    | PR gate: fmt / init / validate / tflint / plan, with a plan comment on the PR and a `terraform/plan-noop` commit status on the PR head (see below). The comment and the job log carry only the last 60,000 characters of a large plan, so both print resource header counts to reconcile against the `Plan:` line, and the full output is uploaded as the `plan-output-<root module>-<hash>` artifact (14 days).                |
| `standard-cd.yaml`    | Push-to-main plan → apply (split plan/apply environments and client IDs), plus manual `apply`/`destroy` dispatch.                                                                                                                                                                                                                                                                                                               |
| `standard-drift.yaml` | Scheduled `-detailed-exitcode` plan that files/updates a `terraform-drift` issue. The issue body leads with the `Plan:` line and resource header counts, and only carries a slice of a large plan (from the first resource header onward where that fits, else the last 60,000 characters); the full output is uploaded as the `drift-plan-<root module>-<hash>` artifact (14 days). It also raises a stale state lock (below). |

<!-- markdownlint-enable MD013 -->

Azure support is declarative only (the `azure_oidc` flag + ID inputs set `ARM_*` env);
there are no Azure-specific steps. The legacy `azure-ci`/`azure-cd` family was removed
2026-07-06 after its last consumer (terraform-azure-platform) cut over to `standard-*` —
it remains in Git history and the pre-removal tags if ever needed.

## Versioning & pinning

Consumers pin `uses:` references to a release tag or commit SHA, never `@main` (the two
Azure repositories still track `main` and are the exception until they are pinned). These
workflows run with the caller's apply credentials, so an unpinned ref means any push to
this repo's `main` executes in every apply pipeline in the estate. Renovate (house
preset) converts tag refs to `SHA # vX.Y.Z` pins and bumps them via PR.

```yaml
uses: codelooks-com/terraform-workflows/.github/workflows/standard-ci.yaml@v1.4.0
```

Pin each internal composite action to an existing reviewed commit. After an
action changes, merge it first. Update the workflow references in a second PR
and compare the action directories at the pinned commit with the intended
release. Renovate leaves these internal pins alone.

Review dependency changes before merging. The two Azure callers trust the
workflow on `main` through their OIDC subjects, so a library merge changes
their next run. Coordinate any switch to a different ref with federation.
Keep automerge off and the required `actionlint` check enabled. It checks
lint and offline tests. On same-repository PRs it also checks the successful
handoffs and non-overlapping intervals of the first queue test. Push a new
commit to repeat a failed queue test.

After the checks pass, tag the reviewed merge commit with a new version and
update pinned consumers through separate PRs. All internal action references
must resolve before the release is tagged.

## The `terraform/plan-noop` status

On a `pull_request` run, `standard-ci` posts a commit status on the PR's head
commit after the plan. Its context is `terraform/plan-noop`, with
`/<root_module_folder_relative_path>` appended when the root module is not `.`,
so matrix legs do not overwrite each other.

| State     | When                                                                                                                                                                       |
| --------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `success` | The plan exited 0, printed `No changes.`, and has no resource headers, no `Plan:` line and no `Changes to Outputs:`.                                                       |
| `pending` | Anything else that planned: creates, updates, replacements, destroys, imports, forgets and output-only changes. Description: "Plan changes infrastructure; merge by hand". |
| `failure` | The plan failed, or an earlier step stopped it running.                                                                                                                    |

The status is what Renovate reads for a repository that extends
`github>LukeEvansTech/renovate-config:terraform-plan-gated`: that preset turns
automerge on for Terraform updates with `platformAutomerge: false`, so Renovate
merges only when every status is green, and a `pending` plan stays open for a
person to read and merge by hand. The status is not a required check, so that
hand merge needs no admin rights.

Callers must grant `statuses: write` to the CI job. Without it the POST fails
and the job fails, which holds the PR rather than letting it through. Extend the
preset only in a repository whose CI already posts the status: a repository that
gets no status would have nothing holding a changing plan.

## Stale state lock alert

A run that dies mid-plan or mid-apply can leave the state locked, and every later
plan and apply then fails with `Error acquiring the state lock` until someone
runs `force-unlock`. `standard-drift` plans with `-lock-timeout=0s`, and when it
hits that error it reads the lock's ID and creation time. If the lock is over
an hour old and no other workflow run in the repository is in progress, it
opens (or updates) one issue labelled `terraform-lock`, titled
`Terraform state lock stuck: <repo>` (plus a space and `(<root module>)` when the root is
not `.`). The issue carries the lock ID and the exact `force-unlock` command,
and the run fails. It never unlocks anything itself. A later run that acquires
the lock closes the issue.

Listing in-progress runs needs `actions: read`, so drift callers grant it
alongside `issues: write`. Without it, or when the lock's age cannot be read,
no `terraform-lock` issue is raised and the plan error takes the usual path
(a failed run and an errored drift issue).

## standard-\* inputs

All three accept:

| Input                              | Default         | Notes                                                                                                                                                                                                                                                                          |
| ---------------------------------- | --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `engine`                           | `opentofu`      | `opentofu` \| `terraform` (Terraform pending the parity gate).                                                                                                                                                                                                                 |
| `engine_version`                   | `1.12.3`        | CLI version (pinned OpenTofu; Renovate bumps the default). Callers should still pin explicitly.                                                                                                                                                                                |
| `runner`                           | `ubuntu-latest` | Pass an ARC scale-set name (e.g. `terraform-vsphere`) to run on the cluster.                                                                                                                                                                                                   |
| `root_module_folder_relative_path` | `.`             | Root module location.                                                                                                                                                                                                                                                          |
| `op_secrets`                       | `""`            | Multiline `ENV_NAME=op://vault/item/field` list (cloud runners).                                                                                                                                                                                                               |
| `azure_oidc`                       | `false`         | Authenticate to Azure via GitHub OIDC (federated, no secrets) instead of 1Password. Sets `ARM_*` env and requests an `id-token`.                                                                                                                                               |
| `tenant_id`                        | `""`            | Azure tenant ID (used when `azure_oidc: true`).                                                                                                                                                                                                                                |
| `subscription_id`                  | `""`            | Azure subscription ID (used when `azure_oidc: true`).                                                                                                                                                                                                                          |
| `backend_config`                   | `""`            | Multiline `key=value` list passed to `init` as `-backend-config` flags. For repos with a _partial_ backend block (e.g. an empty `backend "azurerm" {}`). Empty ⇒ bare `init`.                                                                                                  |
| `extra_env`                        | `""`            | Multiline `KEY=value` list exported into the job env (via `$GITHUB_ENV`) before `init`/`plan`/`apply`. For provider tuning such as `AZAPI_RETRY_GET_AFTER_PUT_MAX_TIME`. Empty ⇒ no-op.                                                                                        |
| `environment`                      | `""`            | **`standard-ci` / `standard-drift`**: GitHub Environment to bind the plan/drift job to. Needed when the repository customizes its OIDC subject to require the `environment` claim. Empty ⇒ no environment. (`standard-cd` already has `plan_environment`/`apply_environment`.) |

`standard-ci.yaml` / `standard-drift.yaml` also accept `client_id` (the Azure AD app for
OIDC). `standard-cd.yaml` additionally requires `plan_environment` and `apply_environment`
(GitHub Environment names), accepts `action` (`apply` \| `destroy`), and takes **split**
`plan_client_id` / `apply_client_id` so the plan and apply phases can use different
service principals (read-only plan SP, write apply SP) to preserve least privilege.

> **Why the input names differ:** the asymmetry is deliberate, not drift. `standard-ci`
> and `standard-drift` run a single read-only phase, so one `client_id` suffices.
> `standard-cd` runs two phases with different privilege levels, so its identity and
> environment inputs are split (`plan_*` / `apply_*`). Renaming ci/drift's `client_id`
> to `plan_client_id` for symmetry would be a breaking change for every consumer with
> no privilege benefit — a single-phase workflow has nothing to split.

### Provider lock file

Every `init` in `standard-ci`, `standard-cd` and `standard-drift` runs with
`-lockfile=readonly`. Commit `.terraform.lock.hcl` next to the root module. The jobs
install the versions it lists and stop at `Init` with `Provider dependency changes
detected` when the root needs a provider the file does not list, or the file lists one
that neither the configuration nor the state uses. A root that uses only built-in
providers needs no file.

A file that lists the right providers but lacks some of their hashes still passes when
one hash matches the package. `Init` then prints the warning `Provider lock file not
updated`. Run `tofu init` locally and commit the result to clear it.

The workflows never write the file, so change it in the pull request that needs it:

- **Upgrade a provider:** run `tofu init -upgrade` and commit the lock file with any
  constraint change. Renovate does the same. When a provider comes from a mirror that
  serves no hashes for other platforms, add the runner's with
  `tofu providers lock -platform=linux_amd64` and that mirror's option.
- **Add a provider:** run `tofu init` and commit the new entry.
- **Remove a provider:** first remove its resources and keep both its
  `required_providers` entry and its lock entry. After that apply, remove both entries in
  a second pull request. Removing them together with the resources fails, because the
  state still needs the provider. Keeping only the lock entry fails after the apply.

A caller that already sets `TF_CLI_ARGS_init=-lockfile=readonly` in `extra_env` can keep
it or drop it. `extra_env` cannot turn the option off, and `-upgrade` there stops `init`.

### Runs on `main`

`standard-cd` and `standard-drift` run on `main` only. On any other ref the plan,
apply and drift jobs stop at their start, before checkout and before any value is
loaded. This holds for every event, including a manual dispatch from a branch. A
caller that needs another ref sets `allow_other_refs: true`. The input defaults to
`false`. With this option, CD checks the selected branch's current commit before
both plan and apply on manual runs and reruns. Tags stay blocked. An opted-in
pull request can use its merge ref on the first attempt for the queue test.
Main-only change policies and environment rules still apply. `standard-ci` is
not affected.

### Protected deployments

Set `protect_plan: true` on an OpenTofu CD caller and pass a dedicated
`PLAN_PASSPHRASE` secret (32 random bytes encoded as hex, unique per repository).
The plan and apply jobs use the same secret. Rotate it between runs. A missing
or changed key requires a fresh plan. Only the saved plan is encrypted, and the
artifact expires after one day. Backend state configuration stays unchanged.
Use trusted roots and providers. OpenTofu child processes inherit the plan
encryption settings. The protected steps require jq on the runner.

Protected deployments reject destroy mode. When the plan would delete, replace
or forget an object, review the human-readable plan. Dispatch only that root on
current `main` with the complete `confirm_delete_sha` value from the error
(`commit:sha256`). The digest identifies the caller repository, root, commit,
called workflow revision, destructive addresses, action order and old object
IDs. When an ID is absent, the digest includes the previous object. Key rotation invalidates confirmations. Review any
other additions and updates separately. They fall outside this digest.

The runner needs `sha256sum` and `/dev/urandom`. Only an artifact from this attempt with the
checked checksum and a timestamp under 24 hours old may be applied. After a
failure, reconcile partial changes, then start a fresh run on current `main`
or rerun **all** jobs there. A failed-jobs-only retry cannot reuse a plan.
Encryption does not hide ordinary CLI output, PR comments or drift reports.

An unprotected plan artifact can contain sensitive values. When both
`protect_plan` and `allow_unprotected_plan` are false, the plan job stops
before creating or uploading a plan. `allow_unprotected_plan` defaults to
`false` and has no effect when `protect_plan` is true.

`standard-cd` first accepted `allow_unprotected_plan` in `v1.4.0`. For a
Terraform or destroy caller that accepts an unprotected plan, set both
`protect_plan: false` and `allow_unprotected_plan: true` explicitly. If
upgrading from an earlier release, update the workflow pin and the inputs
together. Only the `standard` policy without state backups permits an
unprotected plan.

### Existing state and recovery copies

Use `state_key`, `state_bucket`, `backup_endpoint` and `backup_runner` on a
protected deployment. The first two must match
the initialized S3 backend in the default workspace. The reader endpoint
must match the backend endpoint. Empty or missing managed state stops the plan.
For an intentional first deployment, review the empty state and the target
account independently before omitting the backup inputs. Enable them as
soon as the state is populated. Do not use this exception for a lost state.

Select a Linux x64 runner with Python 3, cURL with SigV4 support and TLS
access to both endpoints. The copy job checks out this workflow revision
with a read-only token and installs a checksum-verified age binary.

The two backup jobs need the seven variables below. Supply them in one of three ways:

- `backup_environment` names a GitHub Environment. The backup jobs run in it and read
  its `TF_ENV` secret, in the format of
  [environment secrets](#credential-model-environment-secrets). Limit the environment
  to `main`.
- The backup runner holds them in its own environment.
- `backup_op_secrets` lists 1Password references. The caller then passes
  `OP_SERVICE_ACCOUNT_TOKEN`. A name that one of the other two supplies is not fetched.

A backup job without all seven stops and names the missing ones, so nothing is applied
without a copy of the prior state. The variables are:

- `SOURCE_ACCESS_KEY_ID`, `SOURCE_SECRET_ACCESS_KEY` and `SOURCE_ENDPOINT`
  identify the source store in region `auto`. Prefer a read-only principal.
- `DEST_ACCESS_KEY_ID`, `DEST_SECRET_ACCESS_KEY` and `DEST_BUCKET` identify
  the backup writer in region `us-east-1`. Grant write access only to the
  recovery bucket. Keep separate snapshots beyond the writer's control.
- `AGE_RECIPIENT` is a public age recipient. Keep its private identity and a
  read-only recovery credential outside the deployment job.

An encrypted copy of the prior state must succeed before apply. After a
successful or failed apply, CD keeps the state queue slot until the
backup finishes. Each attempt copies the raw state in memory and encrypts
it before upload under `<state key>/<serial>/<nonce>-<ciphertext SHA256>.age`.
A failed backup fails CD. Freeze further changes, verify the applied state
and retry the copy independently before proceeding. Cancellation, manual
state edits and writes outside this workflow require separate reconciliation.

For a restore drill, download a selected object with the recovery identity,
compare its SHA256 with the filename and decrypt with `age -d -i` into an
isolated, access-restricted directory with no configured backend. Compare
lineage, serial, resource addresses and provider IDs with the approved copy.
Keep raw state and keys out of logs, Git and build artifacts. Never push
over a newer state. Resume one writer at a time after reviewing a fresh plan.

### Workload safeguards

`change_policy` defaults to `standard`. `state-only` requires a manual main
dispatch and permits reads, imports and address moves without resource writes.
Review imports and moves and confirm the exact set with `confirm_delete_sha`.
`vm-maintenance` includes all existing virtual machine mutations in the
manual confirmation. Treat unknown power intent as protected. Review the
initial power inventory and backups, then authorize only the intended set
during a maintenance window. Creating an adopted template VM without a
clone source is blocked even with confirmation. A changed VM refresh can
invalidate a confirmation. Review the new plan before retrying. Restore or import it first.

### Job timeouts

Each job sets `timeout-minutes` from a `number` input, so a hung job stops well short of
GitHub's 360-minute default. Callers that pass nothing get the defaults below:

| Input                   | Default | Notes                                                                                                                      |
| ----------------------- | ------- | -------------------------------------------------------------------------------------------------------------------------- |
| `timeout_minutes`       | `15`    | **`standard-ci`**: the `Validate & Plan` job.                                                                              |
| `timeout_minutes`       | `75`    | **`standard-drift`**: the `Detect drift` job.                                                                              |
| `plan_timeout_minutes`  | `15`    | **`standard-cd`**: the `Plan` job.                                                                                         |
| `apply_timeout_minutes` | `100`   | **`standard-cd`**: the `Apply` job. Keep it generous: killing an apply midway can leave state locked or resources tainted. |

Each default is roughly three times the slowest successful run across every caller's
last 20 runs (October 2026); the input descriptions in each workflow file carry the
measured figures.

## Concurrency

CD and drift use one workflow-level group per repository and root,
`<owner/repo>-<root_module_folder_relative_path>-tfstate`. CD holds the
slot across both environments, including the gap between plan and apply.
Use a canonical path for each state. Leave the caller free of additional
single-slot concurrency groups. Independent matrix roots can run together.

[GitHub queues up to 100 pending runs](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)
with `queue: max`. Arrival at the queue determines order. Reconcile failed
migrations before proceeding with dependent merges. Check the deployed SHA
after a burst of pushes and drain the queue before changing the group.
A pending environment approval holds drift and later deployments for that
root. Cancel an abandoned run promptly. Approving a plan after 24 hours
cannot deploy it and requires a fresh run.
Manual runs and reruns must use current `main`. Ordinary pushes can include
intermediate migrations and stay eligible when another change arrives.

### CI runners

CI runs formatting and TFLint on a fresh GitHub-hosted runner with only
`contents: read`, before starting the plan on the caller's runner. Lint can
use local modules without provider credentials. If a rule needs downloaded
modules, make them available without privileged access before enabling it.
Allow GitHub-hosted Linux runners and budget for one static job per root.
The required `Validate & Plan` check fails if static checks fail or stop.
It also fails for a pull request from another repository. In that case the job
runs on a GitHub-hosted runner and stops before checkout and before it loads
1Password secrets. Before moving changes from a fork to a branch in the
caller repository, have a maintainer review the exact revision, including
workflow changes. Repeat the review before pushing further changes from
the fork to that branch.

**Actions Runner Controller (ARC).** The hosted fork check first shipped in
`v1.4.0` and applies only to the `Validate & Plan` job in `standard-ci`.
Other jobs have their own runner selection.
Keep workflows for pull requests from forks disabled in the caller's Actions
settings. Restrict the runner group to trusted private repositories. Where
supported, also limit the group to approved workflows.

CI plans run in a separate group per PR and root. They use `-lock=false` and
can see an earlier state during an apply. CD and drift keep backend locking.

## Credential model (1Password)

In this model, credentials come from **1Password** on cloud runners and from
the **runner pod env** on ARC cluster runners. For plan, apply and drift, both
runner types can also use [environment secrets](#credential-model-environment-secrets).

- **Cloud runners:** pass an `op_secrets` input (multiline `ENV_NAME=op://vault/item/field`)
  plus a single `OP_SERVICE_ACCOUNT_TOKEN` secret. The
  `load-op-secrets` action alone receives the service token. It resolves the references into the
  job environment after CI lint and before init/plan/apply.
- **Cluster (ARC) runners:** creds arrive via the pod's `envFrom`. `load-op-secrets` leaves
  alone any `op_secrets` variable the runner's environment already holds, masks its value in
  logs and fetches only the rest, so a caller can keep one `op_secrets` list and move between
  runner types. It fetches nothing when the runner holds them all or no
  `OP_SERVICE_ACCOUNT_TOKEN` is set. The same applies to `backup_op_secrets` on the backup
  runner. A variable set any other way before the step, such as `extra_env`, wins in the
  same way, so do not reuse those names in `op_secrets`.

Example `op_secrets` for a PR plan with read-only state access and locking disabled.
Use a dedicated vault containing only the values the job needs.

```yaml
op_secrets: |
  AWS_ACCESS_KEY_ID=op://example-plan/state/RO_ACCESS_KEY_ID
  AWS_SECRET_ACCESS_KEY=op://example-plan/state/RO_SECRET_ACCESS_KEY
  AWS_ENDPOINT_URL_S3=op://example-plan/state/S3_ENDPOINT
  TF_VAR_example_api_key=op://example-plan/provider/API_KEY
```

Replace the example provider variable with the one your module needs. Limit
the service account to that vault and the token to the caller. Apply needs
separate write credentials and locking enabled. NextDNS uses environment
secrets instead.

## Credential model (environment secrets)

A caller can keep the values a job needs in a secret of the GitHub Environment the job
runs in and pass it as `TF_ENV`. Each environment has its own copy, so the PR plan, the
CD plan and the apply can each receive different values.

```yaml
jobs:
  ci:
    uses: codelooks-com/terraform-workflows/.github/workflows/standard-ci.yaml@<sha> # vX.Y.Z
    with:
      environment: example-pr
    secrets:
      TF_ENV: ${{ secrets.TF_ENV }}
```

- `TF_ENV` holds one `NAME=value` per line. Blank lines and lines starting with `#` are
  skipped. A value is everything after the first `=` and must fit on one line.
- The plan, apply and drift jobs export every value after `extra_env` and before the
  1Password load. A name set here is not fetched again from `op_secrets`, so a caller
  can move one variable at a time.
- `PATH`, `BASH_ENV`, `ENV`, `NODE_OPTIONS`, `LD_*`, `GITHUB_*`, `RUNNER_*`, `ACTIONS_*`
  and `OP_*` are refused. A line in any other form stops the job before anything is
  exported, and only its line number is reported.
- A value of 8 characters or more is masked in logs. A shorter one is exported without a
  mask and the step lists its name: a mask that short would replace the same text all
  over the log, and the runner drops a job output that contains a masked string. Keep
  ordinary settings in `extra_env`.
- Bind `standard-ci` and `standard-drift` with `environment`. `standard-cd` reads the
  secret once in `plan_environment` and once in `apply_environment`. It applies a saved
  plan, so give both the same `TF_VAR_*` values. With `backup_environment` it also reads
  the secret in the two backup jobs. Without it those jobs do not receive `TF_ENV`.
- The caller passes the secret by name as above. A secret of the environment takes
  precedence over a repository or organization secret of the same name. Without the
  secret the step exports nothing.

`PLAN_PASSPHRASE` can be a secret of the plan and apply environments in the same way.

Use one environment for each kind of job:

| Job                    | Input                                | Deployment branches | Values                                           |
| ---------------------- | ------------------------------------ | ------------------- | ------------------------------------------------ |
| Pull request plan      | `environment` of `standard-ci`       | every branch        | read-only state key, read-only provider access   |
| CD plan and drift      | `plan_environment` and `environment` | `main` only         | read-write state key (both take the state lock)  |
| Apply                  | `apply_environment`                  | `main` only         | read-write state key, provider access to apply   |
| State copies around CD | `backup_environment`                 | `main` only         | recovery reader and writer keys, `AGE_RECIPIENT` |

A secret at repository or organization level is available to a workflow on any branch.
Remove one there once no job reads it. The same holds for values in the environment of
a runner that branch workflows can select.

`scripts/set-env-secret.sh` fills these secrets with the `gh` and `op` CLIs of the
signed-in user. It reads a file of `NAME=op://vault/item/field` lines, sends the resolved
lines to `gh secret set` on standard input and prints the names only.

```bash
scripts/set-env-secret.sh values <owner/repo> <environment> <references file>
scripts/set-env-secret.sh plan-key <owner/repo> <plan environment> <apply environment>
```

## Credential model (Azure OIDC — federated, no secrets)

Azure repos can skip 1Password entirely and authenticate with **GitHub OIDC federated
credentials** — no client secrets stored anywhere. Set `azure_oidc: true` and pass the
client/tenant/subscription IDs; the workflow sets `ARM_USE_OIDC`/`ARM_USE_AZUREAD` and the
job requests an `id-token`. The consumer keeps an `azurerm` backend block in its own
`backend.tf` (the workflows are backend-agnostic).

```yaml
# ci.yaml caller
jobs:
  ci:
    permissions:
      { contents: read, pull-requests: write, statuses: write, id-token: write }
    uses: codelooks-com/terraform-workflows/.github/workflows/standard-ci.yaml@v1.4.0
    with:
      engine: opentofu
      azure_oidc: true
      client_id: ${{ vars.PLAN_CLIENT_ID }}
      tenant_id: ${{ vars.ARM_TENANT_ID }}
      subscription_id: ${{ vars.ARM_SUBSCRIPTION_ID }}
```

**Prerequisite:** federated credentials on the SP(s) whose subjects match the jobs that use
them — `repo:<org>/<repo>:pull_request` (ci plan), `repo:<org>/<repo>:environment:<env>`
(cd plan/apply), and `repo:<org>/<repo>:ref:refs/heads/<default-branch>` (scheduled drift).

## R2 backend block (copy into each consumer repository)

```hcl
terraform {
  backend "s3" {
    bucket                      = "<BUCKET>"
    key                         = "<repo>/terraform.tfstate"
    region                      = "auto"
    endpoints                   = { s3 = "https://<ACCOUNT_ID>.r2.cloudflarestorage.com" }
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_s3_checksum            = true
    use_lockfile                = true
  }
}
```

## Onboarding a repository

Before using ARC, disable workflows for pull requests from forks in the
caller's Actions settings. Limit the runner group to trusted private
repositories and, where supported, to approved workflows. The
[hosted fork check](#ci-runners) runs only when a workflow calls `standard-ci`.

1. Add the R2 backend block (migrate state with `tofu init -migrate-state` if needed).
2. Add three thin caller workflows (`ci.yaml`, `cd.yaml`, `drift.yaml`) calling the
   `standard-*` reusable workflows. Choose a reviewed revision that includes the
   hosted fork check, `allow_unprotected_plan` and `TF_ENV` (introduced in `v1.4.0`).
3. Set `protect_plan: true` in `cd.yaml` and pass a `PLAN_PASSPHRASE` secret
   (see [Protected deployments](#protected-deployments)). An unprotected plan artifact
   can contain sensitive values, so `standard-cd` stops without `protect_plan` unless
   the caller sets `allow_unprotected_plan: true`.
4. Create GitHub Environments. Where supported, add a required reviewer to the
   apply environment for sensitive or on-premises repositories.
5. On hosted or ARC runners, supply R2 and provider values for plan, apply
   and drift through
   [environment secrets](#credential-model-environment-secrets) or use the
   [1Password and runner pod options](#credential-model-1password).

## Development

```bash
mise install                       # bats, actionlint, pinact, OpenTofu, yq and jq
mise exec -- bats tests/           # composite actions and offline plan protection
mise exec -- actionlint .github/workflows/*.yaml
```
