#!/usr/bin/env bash
# Fill GitHub Environment secrets for the standard-* workflows.
#
#   scripts/set-env-secret.sh values <owner/repo> <environment> <references file> [secret name]
#   scripts/set-env-secret.sh plan-key <owner/repo> <environment>...
#
# values    Reads NAME=op://vault/item/field lines (blank lines and # comments are skipped),
#           resolves each one with the 1Password CLI and stores the NAME=value lines as one
#           secret of that environment. The secret name defaults to TF_ENV.
# plan-key  Stores one new random PLAN_PASSPHRASE in every environment named, so that the
#           plan and apply environments of a repository share it.
#
# Values travel through pipes only. Nothing is printed, written to disk or passed as an
# argument. Needs gh, plus op for values and openssl for plan-key, each already signed in.
set +x
set -euo pipefail

usage() {
	sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 2
}

die() {
	echo "error: $*" >&2
	exit 1
}

need() {
	command -v "$1" >/dev/null || die "$1 is not installed"
}

# check_target REPO ENVIRONMENT...: stop before anything is read when a target does not exist
check_target() {
	local repo=$1 environment
	local repo_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' environment_re='^[A-Za-z0-9._-]+$'
	shift
	[[ "$repo" =~ $repo_re ]] || die "the repository must be given as owner/name"
	for environment in "$@"; do
		[[ "$environment" =~ $environment_re ]] || die "unexpected environment name '${environment}'"
		gh api "repos/${repo}/environments/${environment}" --silent ||
			die "environment '${environment}' was not found in ${repo}. Create it first."
	done
}

values() {
	local repo=$1 environment=$2 file=$3 secret=${4:-TF_ENV}
	local secret_re='^[A-Za-z_][A-Za-z0-9_]*$'
	local line_re='^[A-Za-z_][A-Za-z0-9_]*=op://[^[:cntrl:]]+$'
	local value_re='^[^[:cntrl:]]*[^[:cntrl:][:space:]][^[:cntrl:]]*$'
	local line name value body="" names="" number=0
	need op
	[[ "$secret" =~ $secret_re ]] || die "unexpected secret name '${secret}'"
	[ -r "$file" ] || die "cannot read ${file}"
	check_target "$repo" "$environment"
	while IFS= read -r line || [ -n "$line" ]; do
		number=$((number + 1))
		line="${line%$'\r'}"
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%"${line##*[![:space:]]}"}"
		case "$line" in '' | '#'*) continue ;; esac
		[[ "$line" =~ $line_re ]] || die "${file} line ${number} is not NAME=op://vault/item/field"
		name="${line%%=*}"
		# The same names the workflows refuse to export.
		case "$name" in
			PATH | BASH_ENV | ENV | NODE_OPTIONS | LD_* | GITHUB_* | RUNNER_* | ACTIONS_* | OP_*)
				die "${file} line ${number} sets reserved variable '${name}'"
				;;
		esac
		value="$(op read "${line#*=}")" || die "could not read the reference for ${name}"
		[[ "$value" =~ $value_re ]] || die "the value for ${name} is empty or spans several lines"
		body+="${name}=${value}"$'\n'
		names+=" ${name}"
	done <"$file"
	[ -n "$body" ] || die "${file} holds no references"
	printf '%s' "$body" | gh secret set "$secret" --repo "$repo" --env "$environment"
	echo "${secret} in ${repo} (${environment}) now holds:${names}"
}

plan_key() {
	local repo=$1 key environment
	local key_re='^[0-9a-f]{64}$'
	shift
	need openssl
	check_target "$repo" "$@"
	key="$(openssl rand -hex 32)"
	[[ "$key" =~ $key_re ]] || die "openssl did not return 32 random bytes as hex"
	for environment in "$@"; do
		printf '%s' "$key" | gh secret set PLAN_PASSPHRASE --repo "$repo" --env "$environment" ||
			die "could not store the key in '${environment}'. Run plan-key again so that every environment holds the same key."
	done
	echo "PLAN_PASSPHRASE in ${repo} is new in: $*"
}

[ $# -ge 1 ] || usage
mode=$1
shift
need gh
case "$mode" in
	values)
		[ $# -ge 3 ] && [ $# -le 4 ] || usage
		values "$@"
		;;
	plan-key)
		[ $# -ge 2 ] || usage
		plan_key "$@"
		;;
	*) usage ;;
esac
