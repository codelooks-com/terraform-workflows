# terraform-workflows

Reusable GitHub Actions workflows for the codelooks Terraform/OpenTofu estate.

## Workflows

One family serves the whole estate — Azure and non-Azure alike:

| File | Purpose |
|------|---------|
| `standard-ci.yaml` | PR gate: fmt / init / validate / tflint / plan, with a plan comment on the PR and a `terraform/plan-noop` commit status on the PR head (see below). The comment and the job log carry only the last 60,000 characters of a large plan, so both print resource header counts to reconcile against the `Plan:` line, and the full output is uploaded as the `plan-output-<root module>` artifact (14 days). |
| `standard-cd.yaml` | Push-to-main plan → apply (split plan/apply environments and client IDs), plus manual `apply`/`destroy` dispatch. |
| `standard-drift.yaml` | Scheduled `-detailed-exitcode` plan that files/updates a `terraform-drift` issue. The issue body leads with the `Plan:` line and resource header counts, and only carries a slice of a large plan (from the first resource header onward where that fits, else the last 60,000 characters); the full output is uploaded as the `drift-plan-<root module>` artifact (14 days). It also raises a stale state lock (below). |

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
uses: codelooks-com/terraform-workflows/.github/workflows/standard-ci.yaml@v1.0.0
```

Internal `uses:` references (the composite actions the reusable workflows call) are
pinned to the release tag itself, so a pinned consumer never executes unpinned code.

**Merging dependency bumps.** Renovate's PRs here (third-party action pins, the
OpenTofu `engine_version` default, tflint) merge on a green `actionlint` run
once the diff has been read; there is no plan to judge them by. For a consumer
pinned to a tag the merge changes nothing until the next release is cut by hand
(below), and the release is where the accumulated bumps are read together. Two
consumers, terraform-azure-platform and terraform-azure-workloads, call these
workflows from `main` instead, so for them every merge is a deploy: that is the
reason `automerge` stays off and a human reads each diff. Majors (`!` titles)
are read properly before merging. Renovate never touches this repository's
references to itself: they stay on the tag, because the tag is cut from the
merge commit and a commit cannot pin its own SHA.

**Release procedure** (the tag is self-referencing, so order matters):

1. In the release PR, update every internal `.github/actions/*@<tag>` reference to the
   new tag name.
2. Merge the PR.
3. Immediately tag the merge commit: `git tag vX.Y.Z <merge-sha> && git push origin vX.Y.Z`.
   The internal refs cannot resolve until the tag exists, so cut it straight after merging.

## The `terraform/plan-noop` status

On a `pull_request` run, `standard-ci` posts a commit status on the PR's head
commit after the plan. Its context is `terraform/plan-noop`, with
`/<root_module_folder_relative_path>` appended when the root module is not `.`,
so matrix legs do not overwrite each other.

| State | When |
|-------|------|
| `success` | The plan exited 0, printed `No changes.`, and has no resource headers, no `Plan:` line and no `Changes to Outputs:`. |
| `pending` | Anything else that planned: creates, updates, replacements, destroys, imports, forgets and output-only changes. Description: "Plan changes infrastructure; merge by hand". |
| `failure` | The plan failed, or an earlier step stopped it running. |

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
`Terraform state lock stuck: <repo>` (plus ` (<root module>)` when the root is
not `.`). The issue carries the lock ID and the exact `force-unlock` command,
and the run fails. It never unlocks anything itself. A later run that acquires
the lock closes the issue.

Listing in-progress runs needs `actions: read`, so drift callers grant it
alongside `issues: write`. Without it, or when the lock's age cannot be read,
no `terraform-lock` issue is raised and the plan error takes the usual path
(a failed run and an errored drift issue).

## standard-* inputs

All three accept:

| Input | Default | Notes |
|-------|---------|-------|
| `engine` | `opentofu` | `opentofu` \| `terraform` (Terraform pending the parity gate). |
| `engine_version` | `1.12.3` | CLI version (pinned OpenTofu; Renovate bumps the default). Callers should still pin explicitly. |
| `runner` | `ubuntu-latest` | Pass an ARC scale-set name (e.g. `terraform-vsphere`) to run on the cluster. |
| `root_module_folder_relative_path` | `.` | Root module location. |
| `op_secrets` | `""` | Multiline `ENV_NAME=op://vault/item/field` list (cloud runners). |
| `azure_oidc` | `false` | Authenticate to Azure via GitHub OIDC (federated, no secrets) instead of 1Password. Sets `ARM_*` env and requests an `id-token`. |
| `tenant_id` | `""` | Azure tenant ID (used when `azure_oidc: true`). |
| `subscription_id` | `""` | Azure subscription ID (used when `azure_oidc: true`). |
| `backend_config` | `""` | Multiline `key=value` list passed to `init` as `-backend-config` flags. For repos with a *partial* backend block (e.g. an empty `backend "azurerm" {}`). Empty ⇒ bare `init`. |
| `extra_env` | `""` | Multiline `KEY=value` list exported into the job env (via `$GITHUB_ENV`) before `init`/`plan`/`apply`. For provider tuning such as `AZAPI_RETRY_GET_AFTER_PUT_MAX_TIME`. Empty ⇒ no-op. |
| `environment` | `""` | **`standard-ci` / `standard-drift`**: GitHub Environment to bind the plan/drift job to. Needed when the repository customizes its OIDC subject to require the `environment` claim. Empty ⇒ no environment. (`standard-cd` already has `plan_environment`/`apply_environment`.) |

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

### Protected deployments

Set `protect_plan: true` on an OpenTofu CD caller and pass a dedicated
`PLAN_PASSPHRASE` secret (32 random bytes encoded as hex, unique per repository).
The plan and apply jobs use the same secret. Rotate it between runs. A missing
or changed key requires a fresh plan. Only the saved plan is encrypted, and the
artifact expires after one day. Backend state configuration stays unchanged.
Use trusted roots and providers. OpenTofu child processes inherit the plan
encryption settings. The protected steps require jq on the runner.

Protected deployments reject destroy mode. If an apply would delete, replace
or forget a resource, review the plan and manually dispatch the caller on
`main` with its full commit SHA as `confirm_delete_sha`. Matrix callers must
limit a confirmed run to the one reviewed root. A rerun creates a fresh plan,
so review the current state and any intervening drift first.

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

Every CD plan/apply and drift job takes a concurrency group of
`<owner/repo>-<root_module_folder_relative_path>-tfstate` with `cancel-in-progress: false`,
so runs touching the **same state file** serialise rather than racing.

`standard-ci` is not in that group. GitHub keeps one pending job per group and
cancels the older one when another arrives, so while CI shared it, a PR plan
cancelled a CD apply that was waiting its turn (terraform-azure-platform,
2026-11-02). CI now groups per PR and root module (`…-ci-<PR number>`) and plans
with `-lock=false`: a PR plan never writes state, so it takes no lock and cannot
block an apply, at the cost that a preview taken mid-apply shows the pre-apply
state. Drift stays in the group, since it needs the lock for its stale-lock
check, so a scheduled drift run arriving while a CD apply waits can still cancel
it. That needs two CD runs and the daily drift run to coincide.

The root module is part of the key on purpose. Matrix callers
(`terraform-azure-workloads` runs one leg per workload) have a separate state file per
root module and can safely apply in parallel; a repo-wide key made those legs queue
against each other, and GitHub cancels the older *waiting* run as soon as a second one
arrives — so a multi-workload push silently applied only one workload. Single-root repos
key on the `.` default and are unaffected.

## Credential model (1Password)

Credentials come from **1Password** on cloud runners and from the **runner pod env** on
ARC cluster runners — there are no per-provider GitHub secrets.

- **Cloud runners:** pass an `op_secrets` input (multiline `ENV_NAME=op://vault/item/field`)
  plus a single `OP_SERVICE_ACCOUNT_TOKEN` secret (org-level recommended). The
  `load-op-secrets` action resolves the references into the job env before init/plan/apply.
- **Cluster (ARC) runners:** creds arrive via the pod's `envFrom`; `load-op-secrets` is a
  no-op when no `OP_SERVICE_ACCOUNT_TOKEN` is set.

Example caller `op_secrets` (nextdns):

```yaml
op_secrets: |
  AWS_ACCESS_KEY_ID=op://Talos/cloudflare-r2-tfstate/R2_ACCESS_KEY_ID
  AWS_SECRET_ACCESS_KEY=op://Talos/cloudflare-r2-tfstate/R2_SECRET_ACCESS_KEY
  AWS_ENDPOINT_URL_S3=op://Talos/cloudflare-r2-tfstate/R2_S3_ENDPOINT
  TF_VAR_nextdns_api_key=op://Talos/<nextdns-item>/<field>
```

**Prerequisite:** a 1Password service account with read access to the relevant vault(s),
token stored as the `OP_SERVICE_ACCOUNT_TOKEN` GitHub secret (org-level on codelooks-com).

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
    permissions: { contents: read, pull-requests: write, statuses: write, id-token: write }
    uses: codelooks-com/terraform-workflows/.github/workflows/standard-ci.yaml@v1.0.0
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

1. Add the R2 backend block (migrate state with `tofu init -migrate-state` if needed).
2. Add three thin caller workflows (`ci.yaml`, `cd.yaml`, `drift.yaml`) calling the
   `standard-*` reusable workflows.
3. Create GitHub Environments; add a required reviewer to the apply environment for
   sensitive/on-prem repos.
4. Set R2 + provider secrets (cloud repos) or ensure the ARC runner secret carries them
   (cluster repos).

## Development

```bash
mise install                       # bats, actionlint, pinact, OpenTofu, yq and jq
mise exec -- bats tests/           # composite actions and offline plan protection
mise exec -- actionlint .github/workflows/*.yaml
```
