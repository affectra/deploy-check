#!/usr/bin/env bash
# Asks Affectra whether a container image may be deployed (POST
# /v1/orgs/{org}/deploy-checks, ADR 0125) and fails if it may not. action.yml
# describes the settings, which come from the environment as AFFECTRA_*.
# Needs bash, curl and jq, and docker buildx to resolve a tag.
set -euo pipefail

# escape makes a value safe inside a workflow command.
escape() {
	local s=${1//'%'/'%25'}
	s=${s//$'\r'/'%0D'}
	s=${s//$'\n'/'%0A'}
	printf '%s' "$s"
}
warning() { echo "::warning::$(escape "$1")"; }
fail() {
	echo "::error::$(escape "$1")"
	exit 1
}
output() { [ -z "${GITHUB_OUTPUT:-}" ] || printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"; }
trim() { printf '%s' "${1:-}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

# --- settings ---

command -v curl >/dev/null || fail "curl is not installed on this runner"
command -v jq >/dev/null || fail "jq is not installed on this runner"

org=$(trim "${AFFECTRA_ORG:-}")
[ -n "$org" ] || fail "input organization is empty"
on_unknown=${AFFECTRA_ON_UNKNOWN:-fail} on_error=${AFFECTRA_ON_ERROR:-fail}
case $on_unknown in fail | warn) ;; *) fail "input on-unknown must be fail or warn, not \"$on_unknown\"" ;; esac
case $on_error in fail | warn) ;; *) fail "input on-error must be fail or warn, not \"$on_error\"" ;; esac

base=$(trim "${AFFECTRA_URL:-}")
base=${base:-https://api.affectra.eu}
base=${base%/}
case $base in
https://*) ;;
http://localhost | http://localhost:* | http://127.0.0.1 | http://127.0.0.1:*) ;;
*) fail "url must start with https:// (plain http only for localhost): $base" ;;
esac

key=$(trim "${AFFECTRA_API_KEY:-}")
if [ -n "$key" ]; then
	# Secrets are masked already; this also covers a key passed another way.
	echo "::add-mask::$key"
	case $key in *[!A-Za-z0-9_-]*) fail "the API key has unexpected characters; pass the key exactly as Affectra showed it" ;; esac
elif [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
	fail "no credentials: pass api-key (is the secret set, and may this workflow read it?), or give the job \"permissions: id-token: write\" and trust this repository in Affectra under Trusted publishers"
fi
audience=$(trim "${AFFECTRA_AUDIENCE:-}")
audience=${audience:-$base}

digest=$(trim "${AFFECTRA_DIGEST:-}") image=$(trim "${AFFECTRA_IMAGE:-}")
product=$(trim "${AFFECTRA_PRODUCT:-}") variant=$(trim "${AFFECTRA_VARIANT:-}") version=$(trim "${AFFECTRA_VERSION:-}")

ways=0
[ -z "$digest" ] || ways=$((ways + 1))
[ -z "$image" ] || ways=$((ways + 1))
[ -z "$product$variant$version" ] || ways=$((ways + 1))
[ "$ways" = 1 ] || fail "give one of digest, image, or product and version"

# --- what to check ---

if [ -n "$image" ]; then
	case $image in
	-* | *[[:space:]]*) fail "image is not an image reference: $image" ;;
	*@*) digest=${image##*@} ;;
	*)
		digest=$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "$image") ||
			fail "could not resolve $image to a digest (see the error above). Does the tag exist, and is this job logged in to the registry?"
		echo "$image is $digest"
		;;
	esac
fi
if [ -n "$product$variant$version" ]; then
	[ -n "$product" ] && [ -n "$version" ] || fail "product and version go together"
	subject="$product${variant:+ / $variant} $version"
	request=$(jq -cn --arg p "$product" --arg v "$variant" --arg ver "$version" \
		'{product: $p, version: $ver} + (if $v == "" then {} else {variant: $v} end)')
else
	[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] ||
		fail "not a digest: \"$digest\"; it is sha256: and 64 lowercase hex characters. For a tag, use the image input"
	subject=${image:-$digest}
	request=$(jq -cn --arg d "$digest" '{digest: $d}')
fi

# pass ends the step well and hands over the digest to deploy.
pass() {
	output digest "$digest"
	exit 0
}

# --- ask ---

tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/affectra.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
umask 077
uri() { jq -rn --arg v "$1" '$v | @uri'; }
# Credentials go to curl in a file, not on the command line, where the runner's
# process list would show them.
bearer=$key
if [ -z "$key" ]; then
	printf 'header = "Authorization: Bearer %s"\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" >"$tmp/github"
	bearer=$(curl --silent --show-error --fail --config "$tmp/github" --retry 4 --connect-timeout 10 --max-time 30 \
		"$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$(uri "$audience")" | jq -r '.value // empty') ||
		fail "could not get an OIDC token from GitHub"
	case $bearer in "" | *[!A-Za-z0-9._-]*) fail "GitHub returned no usable OIDC token" ;; esac
	echo "::add-mask::$bearer"
fi
printf 'header = "Authorization: Bearer %s"\n' "$bearer" >"$tmp/auth"

# no_answer applies on-error: Affectra is down, unreachable or over a budget.
no_answer() {
	[ "$on_error" = fail ] || {
		warning "$1. Deploying $subject without a check, because on-error is warn"
		pass
	}
	fail "$1. Not deploying $subject unchecked; set on-error: warn to deploy anyway"
}

# Retries are done here, not by curl: a 429 is retried once after Retry-After,
# no connection and 408/5xx up to 4 times with backoff.
transient=0 rate_limited=0
while :; do
	code=$(curl --silent --show-error --config "$tmp/auth" --connect-timeout 10 --max-time 30 \
		-H "Content-Type: application/json" --data "$request" \
		-D "$tmp/headers" -o "$tmp/response" -w '%{http_code}' \
		"$base/v1/orgs/$(uri "$org")/deploy-checks") || code=000
	case $code in
	000 | 408 | 5??)
		[ "$transient" -lt 4 ] || break
		sleep $((1 << transient))
		transient=$((transient + 1))
		;;
	429)
		[ "$rate_limited" = 0 ] || break
		wait=$(tr -d '\r' <"$tmp/headers" | sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*//p' | tail -n 1)
		# No number of up to 3 digits (a date, or nothing): 30 s. At most 2 minutes.
		[[ $wait =~ ^[0-9]{1,3}$ ]] || wait=30
		[ "$((10#$wait))" -le 120 ] || break
		echo "Affectra is rate limiting (429); trying again in ${wait}s"
		sleep "$wait"
		rate_limited=1
		;;
	*) break ;;
	esac
done

# Errors are problem details (RFC 9457); anything else, such as a proxy's page, is left out.
detail=$(jq -r 'select(.detail | type == "string") | ": " + .detail + (if (.code | type) == "string" then " [" + .code + "]" else "" end)' \
	"$tmp/response" 2>/dev/null) || detail=""
case $code in
200) ;;
000) no_answer "Could not reach Affectra at $base" ;;
408 | 429 | 5??) no_answer "Affectra could not answer ($code)$detail" ;;
401)
	[ -n "$key" ] || fail "Affectra rejected the GitHub OIDC token (401). Does this Affectra instance accept GitHub Actions tokens for audience \"$audience\"?"
	fail "Affectra rejected the API key (401). Is it revoked, or from another Affectra instance?"
	;;
404)
	[ -n "$key" ] || fail "organization \"$org\" does not trust ${GITHUB_REPOSITORY:-this repository} for this run (404). An admin adds it in Affectra under Trusted publishers; check its workflow, ref and environment restrictions (this run: ${GITHUB_WORKFLOW_REF:-unknown workflow})"
	fail "organization \"$org\" not found for this API key (404), or this Affectra instance has no deploy checks yet"
	;;
*) fail "the deploy check failed ($code)$detail" ;;
esac

# --- the verdict ---

verdict=$(jq -r '.verdict | strings' "$tmp/response" 2>/dev/null) || verdict=""
case $verdict in allow | deny | unknown) output verdict "$verdict" ;; esac
case $verdict in
allow)
	echo "Affectra allows $(escape "$subject")"
	pass
	;;
deny)
	# A tool proxy's key and a GitHub token get no releases.
	releases=$(jq -r '[.releases[]? | "\(.product)\(if .variant == "default" then "" else " / " + .variant end) \(.version) (archived \(.archived_at[:10]))"] | .[:5] | join(", ")' "$tmp/response")
	why="every release that has it is archived${releases:+: $releases}"
	[ -n "$digest" ] || why="the release is archived"
	fail "Affectra refuses $subject: $why. To deploy it after all, an admin unarchives the release"
	;;
unknown)
	msg="Affectra knows no release for $subject"
	[ -z "$digest" ] || msg="$msg: no trusted attestation names its digest. For a multi-platform image, check the digest of its index"
	[ "$on_unknown" = fail ] || {
		warning "$msg. Deploying it, because on-unknown is warn"
		pass
	}
	fail "$msg. Set on-unknown: warn to deploy such images"
	;;
*) fail "Affectra's answer has no verdict this action knows: \"$verdict\"" ;;
esac
