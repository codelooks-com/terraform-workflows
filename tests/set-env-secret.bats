#!/usr/bin/env bats

# Stand-ins on PATH: op prints a value derived from the reference, gh records its
# arguments and standard input. No account or network is involved.
setup() {
	bin="$BATS_TEST_TMPDIR/bin"
	mkdir -p "$bin"
	cat >"$bin/op" <<'EOF'
#!/bin/bash
[ "$1" = read ] || exit 2
case "$2" in
  */missing) exit 1 ;;
  */empty) ;;
  */lines) printf 'a\nb\n' ;;
  *) printf 'value of %s\n' "$2" ;;
esac
EOF
	cat >"$bin/gh" <<'EOF'
#!/bin/bash
if [ "$1" = api ]; then
  case "$2" in */environments/absent) exit 1 ;; esac
  exit 0
fi
{ printf '%s\n' "$*"; cat; printf '\n--\n'; } >>"$GH_LOG"
EOF
	chmod +x "$bin/op" "$bin/gh"
	export GH_LOG="$BATS_TEST_TMPDIR/gh.log"
	PATH="$bin:$PATH"
	refs="$BATS_TEST_TMPDIR/refs.env"
}

@test "references are resolved, sent on standard input and reported by name only" {
	printf '%s\n' '# state' 'AWS_ACCESS_KEY_ID=op://Vault Name/item/key' '' '  TF_VAR_token=op://v/i/token  ' >"$refs"
	run scripts/set-env-secret.sh values owner/repo env-pr "$refs"
	[ "$status" -eq 0 ]
	[ "$output" = "TF_ENV in owner/repo (env-pr) now holds: AWS_ACCESS_KEY_ID TF_VAR_token" ]
	[ "$(cat "$GH_LOG")" = $'secret set TF_ENV --repo owner/repo --env env-pr\nAWS_ACCESS_KEY_ID=value of op://Vault Name/item/key\nTF_VAR_token=value of op://v/i/token\n\n--' ]
	run scripts/set-env-secret.sh values owner/repo env-pr "$refs" TF_ENV_B
	[ "$output" = "TF_ENV_B in owner/repo (env-pr) now holds: AWS_ACCESS_KEY_ID TF_VAR_token" ]
}

@test "nothing is stored when a reference, a value or the target is unusable" {
	for bad in 'NAME=plain' 'NAME=op://v/i/missing' 'NAME=op://v/i/empty' 'NAME=op://v/i/lines' 'PATH=op://v/i/f'; do
		printf '%s\n' 'GOOD=op://v/i/f' "$bad" >"$refs"
		run scripts/set-env-secret.sh values owner/repo env-pr "$refs"
		[ "$status" -eq 1 ]
		[[ "$output" != *"value of"* ]]
	done
	printf '%s\n' '# nothing yet' >"$refs"
	run scripts/set-env-secret.sh values owner/repo env-pr "$refs"
	[ "$status" -eq 1 ]
	printf '%s\n' 'GOOD=op://v/i/f' >"$refs"
	run scripts/set-env-secret.sh values owner/repo absent "$refs"
	[ "$status" -eq 1 ]
	run scripts/set-env-secret.sh values not-a-repository env-pr "$refs"
	[ "$status" -eq 1 ]
	run scripts/set-env-secret.sh plan-key owner/repo env-plan absent
	[ "$status" -eq 1 ]
	[ ! -e "$GH_LOG" ]
}

@test "one new plan key reaches every environment named" {
	run scripts/set-env-secret.sh plan-key owner/repo env-plan env-apply
	[ "$status" -eq 0 ]
	[ "$output" = "PLAN_PASSPHRASE in owner/repo is new in: env-plan env-apply" ]
	[ "$(grep -c '^secret set PLAN_PASSPHRASE --repo owner/repo --env env-' "$GH_LOG")" = 2 ]
	[ "$(grep -cE '^[0-9a-f]{64}$' "$GH_LOG")" = 2 ]
	[ "$(grep -E '^[0-9a-f]{64}$' "$GH_LOG" | sort -u | wc -l | tr -d ' ')" = 1 ]
}
