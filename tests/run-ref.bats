#!/usr/bin/env bats

setup() {
	script=$(yq -r '.jobs.drift.steps[0].run' .github/workflows/standard-drift.yaml)
}

# check_ref REF ALLOW: runs the step with the runner's shell options
check_ref() {
	env -i PATH="$PATH" GITHUB_REF="$1" ALLOW_OTHER_REFS="$2" GITHUB_EVENT_NAME="${3:-workflow_dispatch}" GITHUB_RUN_ATTEMPT="${4:-1}" bash -e -o pipefail -c "$script"
}

@test "a run on main continues" {
	for allow in false true; do
		run check_ref refs/heads/main "$allow"
		[ "$status" -eq 0 ]
		[ -z "$output" ]
	done
}

@test "a run on another ref stops unless the caller allows it" {
	for ref in refs/heads/feature refs/heads/main2 refs/heads/x/refs/heads/main; do
		for allow in false '' TRUE 1; do
			run check_ref "$ref" "$allow"
			[ "$status" -eq 1 ]
			[ "$output" = "::error::This workflow runs on main only. Start the run on main, or set allow_other_refs: true in the caller." ]
		done
		run check_ref "$ref" true
		[ "$status" -eq 0 ]
		[ "$output" = "Not on main. Continuing because allow_other_refs is set." ]
	done
}

@test "tags and non-branches stay blocked except the initial pull request handoff" {
	for ref in refs/tags/main refs/pull/7/merge refs/heads/ main ''; do
		run check_ref "$ref" true
		[ "$status" -eq 1 ]
	done
	run check_ref refs/pull/7/merge true pull_request 1
	[ "$status" -eq 0 ]
	run check_ref refs/pull/7/merge false pull_request 1
	[ "$status" -eq 1 ]
	run check_ref refs/pull/7/merge true pull_request 2
	[ "$status" -eq 1 ]
	run check_ref refs/tags/main true push 1
	[ "$status" -eq 1 ]
}

@test "one definition starts the drift and plan jobs and precedes checkout in the apply job" {
	step=$(yq -o json '.jobs.drift.steps[0]' .github/workflows/standard-drift.yaml)
	jq -e '.name == "Require the main branch or an explicit choice" and .if == null and
		.env == {"ALLOW_OTHER_REFS": "${{ inputs.allow_other_refs }}"}' <<<"$step"
	yq -o json 'explode(.)' .github/workflows/standard-cd.yaml | jq -e --argjson step "$step" '
		.jobs.plan.steps[0] == $step and .jobs.apply.steps[1] == $step and
		(.jobs.apply.steps | map(.name) | index("Checkout")) > 1'
	for name in cd drift; do
		yq -o json ".github/workflows/standard-$name.yaml" | jq -e '
			.on.workflow_call.inputs.allow_other_refs | .type == "boolean" and .default == false'
	done
}

@test "the queue test of this repository states that it runs on other refs" {
	yq -o json .github/workflows/actionlint.yaml | jq -e '
		.jobs.handoff.with.allow_other_refs == true and
		(.jobs.handoff.if | contains("github.event_name == '\''pull_request'\''"))'
}
