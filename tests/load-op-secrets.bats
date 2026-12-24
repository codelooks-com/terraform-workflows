#!/usr/bin/env bats

setup() {
	script=$(yq -r '.runs.steps[] | select(.id == "stage") | .run' .github/actions/load-op-secrets/action.yml)
	refs=$'HELD=op://v/i/held\n  WANTED=op://v/i/wanted\n'
}

# stage TOKEN SECRETS [NAME=value...]: prints the step output, what was staged, then the log
stage() {
	local token=$1 secrets=$2 dir status=0
	shift 2
	dir=$(mktemp -d)
	: >"$dir/env"
	: >"$dir/out"
	env -i PATH="$PATH" OP_SERVICE_ACCOUNT_TOKEN="$token" OP_SECRETS="$secrets" "$@" \
		GITHUB_ENV="$dir/env" GITHUB_OUTPUT="$dir/out" bash -c "$script" >"$dir/log" || status=$?
	cat "$dir/out" "$dir/env" "$dir/log"
	rm -r "$dir"
	return "$status"
}

@test "a variable the runner already holds is not fetched from 1Password" {
	all=$'HELD=op://v/i/held\nWANTED=op://v/i/wanted'
	[ "$(stage token "$refs")" = "skip=false"$'\n'"$all" ]
	[ "$(stage token "$refs" HELD=)" = "skip=false"$'\n'"$all" ]
	[ "$(stage token "$refs" HELD=x)" = $'skip=false\nWANTED=op://v/i/wanted\n::add-mask::x\nUsing runner-provided HELD.' ]
	[[ "$(stage token "$refs" HELD=x WANTED=y)" == $'skip=true\n::add-mask::x\n'* ]]
	[[ "$(stage '' "$refs" HELD=x)" == $'skip=true\n::add-mask::x\n'* ]]
	[[ "$(stage '' "$refs")" == $'skip=true\n1Password load skipped'* ]]
	[[ "$(stage token '')" == $'skip=true\n1Password load skipped'* ]]
	[[ "$(stage token "$refs" HELD=$'a%b\rc\n \nd')" == *$'\n::add-mask::a%25b%0Dc\n::add-mask::d\nUsing runner-provided HELD.' ]]
}

@test "a held variable still has its line checked, and shell variables do not count as held" {
	run stage token 'HELD=not-a-reference' HELD=x
	[ "$status" -eq 1 ]
	run stage token 'LD_PRELOAD=op://v/i/f' LD_PRELOAD=x
	[ "$status" -eq 1 ]
	[ "$(stage token 'staged=op://v/i/f')" = $'skip=false\nstaged=op://v/i/f' ]
}
