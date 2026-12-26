#!/usr/bin/env bats

setup() {
	script=$(yq -r '.jobs.plan.steps[] | select(.name == "Load environment values") | .run' .github/workflows/standard-ci.yaml)
}

# export_values VALUES: prints what was exported, then the log
export_values() {
	local dir status=0
	dir=$(mktemp -d)
	: >"$dir/env"
	env -i PATH="$PATH" TF_ENV="$1" GITHUB_ENV="$dir/env" bash -c "$script" >"$dir/log" 2>&1 || status=$?
	cat "$dir/env" "$dir/log"
	rm -r "$dir"
	return "$status"
}

@test "each value is masked and exported under its name" {
	values=$'# state\nAWS_ACCESS_KEY_ID=abc\r\n\n  TF_VAR_token=a=b%c d\n'
	[ "$(export_values "$values")" = $'AWS_ACCESS_KEY_ID=abc\nTF_VAR_token=a=b%c d\n::add-mask::abc\n::add-mask::a=b%25c d\nExported from TF_ENV: AWS_ACCESS_KEY_ID TF_VAR_token' ]
}

@test "nothing is exported without the secret" {
	[ "$(export_values '')" = "No TF_ENV secret passed. Nothing to export." ]
	[ "$(export_values $' \n\t\n')" = "No TF_ENV secret passed. Nothing to export." ]
	[ "$(export_values $'# only a comment\n')" = "Exported from TF_ENV: nothing" ]
}

@test "a malformed line or a reserved name exports nothing and the line is not printed" {
	for bad in 'second line of a value' 'NAME=' 'NAME=  ' '1NAME=x' 'NA ME=x' $'NAME=a\tb' 'export NAME=x'; do
		run export_values $'GOOD=kept-back\n'"$bad"
		[ "$status" -eq 1 ]
		[ "$output" = $'::add-mask::kept-back\n::error::TF_ENV line 2 is not NAME=value with the value on the same line.' ]
	done
	for name in PATH BASH_ENV ENV NODE_OPTIONS LD_PRELOAD GITHUB_TOKEN RUNNER_TEMP ACTIONS_RUNTIME_URL OP_SERVICE_ACCOUNT_TOKEN; do
		run export_values $'GOOD=kept-back\n'"$name=x"
		[ "$status" -eq 1 ]
		[ "$output" = $'::add-mask::kept-back\n'"::error::TF_ENV may not set reserved variable '$name'." ]
	done
}

@test "one definition runs between the extra env and 1Password steps of each plan, apply and drift job" {
	step=$(yq -o json 'explode(.) | .jobs.plan.steps[] | select(.name == "Load environment values")' .github/workflows/standard-ci.yaml)
	for file in .github/workflows/standard-*.yaml; do
		yq -o json 'explode(.)' "$file" | jq -e --argjson step "$step" '
			.on.workflow_call.secrets.TF_ENV.required == false and
			all(.jobs | to_entries[];
				(.value.steps | map(.name)) as $names |
				(if .key == "plan" or .key == "apply" or .key == "drift"
				 then ($names | index("Export extra env") + 1 == index("Load environment values") and
				       index("Load environment values") + 1 == index("Load 1Password secrets")) and
				      [.value.steps[] | select(tostring | contains("TF_ENV"))] == [$step]
				 else (.value.steps | tostring | contains("TF_ENV") | not) end) and
				(.value | del(.steps) | tostring | contains("TF_ENV") | not))'
	done
}
