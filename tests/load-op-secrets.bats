#!/usr/bin/env bats

@test "a variable the runner already holds is not fetched from 1Password" {
	script=$(yq -r '.runs.steps[] | select(.id == "stage") | .run' .github/actions/load-op-secrets/action.yml)
	# stage TOKEN [NAME=value...]: prints the step output, then what was staged
	stage() {
		local token=$1 dir
		shift
		dir=$(mktemp -d)
		: >"$dir/env"
		env -i PATH="$PATH" OP_SERVICE_ACCOUNT_TOKEN="$token" "$@" \
			OP_SECRETS=$'HELD=op://v/i/held\n  WANTED=op://v/i/wanted\n' \
			GITHUB_ENV="$dir/env" GITHUB_OUTPUT="$dir/out" bash -c "$script" >/dev/null
		cat "$dir/out" "$dir/env"
		rm -r "$dir"
	}
	[ "$(stage token)" = $'skip=false\nHELD=op://v/i/held\nWANTED=op://v/i/wanted' ]
	[ "$(stage token HELD=x)" = $'skip=false\nWANTED=op://v/i/wanted' ]
	[ "$(stage token HELD=)" = $'skip=false\nHELD=op://v/i/held\nWANTED=op://v/i/wanted' ]
	[ "$(stage token HELD=x WANTED=y)" = "skip=true" ]
	[ "$(stage '' HELD=x)" = "skip=true" ]
}
