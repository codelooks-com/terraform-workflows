#!/usr/bin/env bats

setup() {
	mkdir "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/sh\necho "No changes."\n' >"$BATS_TEST_TMPDIR/bin/tofu"
	chmod +x "$BATS_TEST_TMPDIR/bin/tofu"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# artifact WORKFLOW JOB ROOT: runs the plan step with a stand-in engine and prints the name it sets
artifact() {
	local script
	script=$(yq -r ".jobs.$2.steps[] | select(.id == \"plan\").run" "$BATS_TEST_DIRNAME/../.github/workflows/standard-$1.yaml")
	cd "$BATS_TEST_TMPDIR"
	: >outputs
	ROOT="$3" ROOT_MODULE="$3" RUN_URL=https://run GITHUB_OUTPUT=outputs GITHUB_STEP_SUMMARY=summary \
		bash -e -o pipefail -c "${script//'${{ steps.engine.outputs.bin }}'/tofu}" >/dev/null
	sed -n 's/^artifact=//p' outputs
}

@test "roots with the same readable name get distinct, stable artifact names" {
	for call in "ci plan plan-output" "drift drift drift-plan"; do
		read -r workflow job prefix <<<"$call"
		names=
		for root in apps/api apps-api . root; do
			name=$(artifact "$workflow" "$job" "$root")
			[ "$name" = "$(artifact "$workflow" "$job" "$root")" ]
			case "$root" in
				apps*) [[ "$name" =~ ^$prefix-apps-api-[0-9a-f]{12}$ ]] ;;
				*) [[ "$name" =~ ^$prefix-root-[0-9a-f]{12}$ ]] ;;
			esac
			names+="$name"$'\n'
		done
		[ "$(printf '%s' "$names" | sort -u | wc -l | tr -d ' ')" = 4 ]
	done
}

@test "the upload and the reports use the name the plan step set" {
	for call in "ci plan" "drift drift"; do
		read -r workflow job <<<"$call"
		yq -o json ".jobs.$job.steps" "$BATS_TEST_DIRNAME/../.github/workflows/standard-$workflow.yaml" | jq -e '
			"${{ steps.plan.outputs.artifact }}" as $name |
			[.[] | select(.id == "upload").with.name] == [$name] and
			([.[] | .env.ARTIFACT_NAME // empty] | length > 0 and all(. == $name))'
	done
}
