#!/usr/bin/env bash
# Runs check.sh against a fake Affectra (test/fake_server.py). Needs bash,
# curl, jq and python3. A fake `sleep` records the waits instead of sleeping,
# and a fake `docker` resolves tags. Usage: test/run.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
top=$(mktemp -d)
srv_pid=""
cleanup() {
	[ -z "$srv_pid" ] || kill "$srv_pid" 2>/dev/null || true
	rm -rf "${top:?}"
}
trap cleanup EXIT

D=sha256:$(printf 'a%.0s' $(seq 64))
mkdir "$top/bin"
cat >"$top/bin/sleep" <<'SH'
#!/bin/sh
echo "$1" >>"$SLEEP_LOG"
SH
cat >"$top/bin/docker" <<SH
#!/bin/sh
for last; do :; done
[ "\$last" = ghcr.io/acme/gateway:1.4.0 ] || { echo "not found" >&2; exit 1; }
echo "$D"
SH
chmod +x "$top/bin/sleep" "$top/bin/docker"

failures=0
# oidc is the job's request token for an OIDC token; empty: no id-token permission.
oidc=""
# check NAME EXIT REQUESTS SLEEPS PATTERN "SCRIPT..." [AFFECTRA_X=value...]
# An empty SCRIPT: nothing listens. Each check has its own $work, with out, ghout and log.
check() {
	local name=$1 want_exit=$2 want_reqs=$3 want_sleeps=$4 pattern=$5 script=$6 port=9 exit_code=0 reqs sleeps
	shift 6
	work=$(mktemp -d "$top/check.XXXXXX")
	touch "$work/log" "$work/sleeps" "$work/ghout"
	if [ -n "$script" ]; then
		# shellcheck disable=SC2086
		python3 "$root/test/fake_server.py" "$work/port" "$work/log" $script &
		srv_pid=$!
		while [ ! -s "$work/port" ]; do command sleep 0.05; done
		port=$(cat "$work/port")
	fi
	env ACTIONS_ID_TOKEN_REQUEST_URL="${oidc:+http://127.0.0.1:$port/token?v=1}" ACTIONS_ID_TOKEN_REQUEST_TOKEN="$oidc" PATH="$top/bin:$PATH" SLEEP_LOG="$work/sleeps" RUNNER_TEMP="$work" GITHUB_OUTPUT="$work/ghout" \
		AFFECTRA_URL="http://127.0.0.1:$port" AFFECTRA_ORG=acme AFFECTRA_API_KEY=testkey "$@" \
		bash "$root/check.sh" >"$work/out" 2>&1 || exit_code=$?
	if [ -n "$srv_pid" ]; then
		kill "$srv_pid" 2>/dev/null || true
		wait "$srv_pid" 2>/dev/null || true
		srv_pid=""
	fi
	reqs=$(($(wc -l <"$work/log")))
	sleeps=$(tr '\n' ' ' <"$work/sleeps")
	sleeps=${sleeps% }
	if [ "$exit_code" = "$want_exit" ] && [ "$reqs" = "$want_reqs" ] && [ "$sleeps" = "$want_sleeps" ] &&
		grep -qF -- "$pattern" "$work/out"; then
		echo "ok   $name"
	else
		echo "FAIL $name: exit $exit_code (want $want_exit), requests $reqs (want $want_reqs), sleeps '$sleeps' (want '$want_sleeps'), output must contain '$pattern'"
		sed 's/^/     /' "$work/out"
		failures=$((failures + 1))
	fi
}
# same NAME WANT GOT
same() {
	if [ "$2" = "$3" ]; then echo "ok   $1"; else
		echo "FAIL $1: want '$2', got '$3'"
		failures=$((failures + 1))
	fi
}
outputs() { tr '\n' ' ' <"$work/ghout"; }

by_digest=AFFECTRA_DIGEST=$D
check "allow" 0 1 "" "Affectra allows" allow "$by_digest"
same "allow: outputs" "verdict=allow digest=$D " "$(outputs)"
same "allow: request" "{\"path\":\"/v1/orgs/acme/deploy-checks\",\"auth\":\"Bearer testkey\",\"body\":{\"digest\":\"$D\"}}" "$(jq -c . "$work/log")"
check "deny names the release" 1 1 "" "Gateway 1.4.0 (archived 2026-11-28)" deny "$by_digest"
same "deny: no digest to deploy" "verdict=deny " "$(outputs)"
check "deny with a tool proxy key" 1 1 "" "every release that has it is archived. To" deny-short "$by_digest"
check "deny isn't lifted by warn" 1 1 "" "Affectra refuses" deny "$by_digest" AFFECTRA_ON_UNKNOWN=warn AFFECTRA_ON_ERROR=warn
check "unknown fails" 1 1 "" "::error::Affectra knows no release for $D: no trusted attestation names its digest" unknown "$by_digest"
same "unknown: no digest to deploy" "verdict=unknown " "$(outputs)"
check "unknown with on-unknown: warn" 0 1 "" "::warning::Affectra knows no release" unknown "$by_digest" AFFECTRA_ON_UNKNOWN=warn
same "unknown with warn: outputs" "verdict=unknown digest=$D " "$(outputs)"
check "unknown isn't an error" 1 1 "" "knows no release" unknown "$by_digest" AFFECTRA_ON_ERROR=warn

check "image: a tag is resolved" 0 1 "" "ghcr.io/acme/gateway:1.4.0 is $D" allow AFFECTRA_IMAGE=ghcr.io/acme/gateway:1.4.0
same "image: the digest is sent" "$D" "$(jq -r .body.digest "$work/log")"
check "image: with a digest, no lookup" 0 1 "" "Affectra allows" allow "AFFECTRA_IMAGE=registry.example/other@$D"
same "image with a digest: outputs" "verdict=allow digest=$D " "$(outputs)"
check "image: tag not found, also with on-error: warn" 1 0 "" "could not resolve" allow AFFECTRA_IMAGE=ghcr.io/acme/none:1 AFFECTRA_ON_ERROR=warn
check "image: not an option for docker" 1 0 "" "not an image reference" allow AFFECTRA_IMAGE=--help

check "names" 0 1 "" "Affectra allows Gate\"way / rev-b 2.1.0" allow 'AFFECTRA_PRODUCT=Gate"way' AFFECTRA_VARIANT=rev-b AFFECTRA_VERSION=2.1.0
same "names: request" '{"product":"Gate\"way","version":"2.1.0","variant":"rev-b"}' "$(jq -c .body "$work/log")"
same "names: outputs" "verdict=allow digest= " "$(outputs)"
check "names: deny doesn't name the release twice" 1 1 "" "Affectra refuses Gateway 1.4.0: the release is archived. To" deny AFFECTRA_PRODUCT=Gateway AFFECTRA_VERSION=1.4.0
check "names: no variant isn't sent" 0 1 "" "allows Gateway 2.1.0" allow AFFECTRA_PRODUCT=Gateway AFFECTRA_VERSION=2.1.0
same "names without variant: request" '{"product":"Gateway","version":"2.1.0"}' "$(jq -c .body "$work/log")"
check "names: a line break can't start a workflow command" 0 1 "" "Gateway%0A::error::x 1" allow "AFFECTRA_PRODUCT=Gateway
::error::x" AFFECTRA_VERSION=1
check "names: product alone" 1 0 "" "go together" allow AFFECTRA_PRODUCT=Gateway

check "nothing given" 1 0 "" "give one of" allow
check "two ways given" 1 0 "" "give one of" allow "$by_digest" AFFECTRA_IMAGE=x:1
check "a tag as digest, also with on-error: warn" 1 0 "" "not a digest" allow AFFECTRA_DIGEST=1.4.0 AFFECTRA_ON_ERROR=warn
check "bad on-error" 1 0 "" "on-error must be" allow "$by_digest" AFFECTRA_ON_ERROR=ignore
check "bad on-unknown" 1 0 "" "on-unknown must be" allow "$by_digest" AFFECTRA_ON_UNKNOWN=allow
check "no credentials" 1 0 "" "no credentials" allow "$by_digest" AFFECTRA_API_KEY=
oidc=request-token no_key=AFFECTRA_API_KEY=
check "GitHub token" 0 1 "" "::add-mask::gh.127.0.0.1.sig" allow "$by_digest" "$no_key"
same "GitHub token: sent, for url as audience" "Bearer gh.127.0.0.1.sig" "$(jq -r .auth "$work/log")"
check "GitHub token: own audience" 0 1 "" "Affectra allows" allow "$by_digest" "$no_key" AFFECTRA_AUDIENCE=https://affectra.example.com
same "GitHub token: own audience sent" "Bearer gh.affectra.example.com.sig" "$(jq -r .auth "$work/log")"
check "a key wins over the GitHub token" 0 1 "" "Affectra allows" allow "$by_digest"
same "a key wins: sent" "Bearer testkey" "$(jq -r .auth "$work/log")"
check "GitHub token: refused deploy" 1 1 "" "is archived. To" deny-short "$by_digest" "$no_key"
check "GitHub token: 401 names the audience" 1 1 "" "GitHub Actions tokens for audience" 401 "$by_digest" "$no_key" AFFECTRA_ON_ERROR=warn
check "GitHub token: 404 says who isn't trusted" 1 1 "" "does not trust acme/gateway" 404 "$by_digest" "$no_key" AFFECTRA_ON_ERROR=warn GITHUB_REPOSITORY=acme/gateway
check "GitHub token: none given" 1 0 "" "no usable OIDC token" allow "$by_digest" "$no_key" AFFECTRA_AUDIENCE=https://bad AFFECTRA_ON_ERROR=warn
oidc=wrong
check "GitHub token: GitHub refuses" 1 0 "" "could not get an OIDC token" allow "$by_digest" "$no_key" AFFECTRA_ON_ERROR=warn
oidc=""
check "plain http" 1 0 "" "must start with https" allow "$by_digest" AFFECTRA_URL=http://affectra.example.com

check "5xx then allow" 0 3 "1 2" "Affectra allows" "503 502 allow" "$by_digest"
check "5xx stays: fails closed" 1 5 "1 2 4 8" "::error::Affectra could not answer (503): problem detail [some.code]" 503 "$by_digest"
same "no answer: no outputs" "" "$(outputs)"
check "5xx with on-error: warn" 0 5 "1 2 4 8" "::warning::Affectra could not answer (503)" 503 "$by_digest" AFFECTRA_ON_ERROR=warn
same "no answer with warn: outputs" "digest=$D " "$(outputs)"
check "unreachable: fails closed" 1 0 "1 2 4 8" "Could not reach Affectra" "" "$by_digest"
check "unreachable with on-error: warn" 0 0 "1 2 4 8" "::warning::Could not reach Affectra" "" "$by_digest" AFFECTRA_ON_ERROR=warn
check "429 then allow" 0 2 "7" "Affectra allows" "429:7 allow" "$by_digest"
check "429 without a number: 30 s" 0 2 "30" "Affectra allows" "429 allow" "$by_digest"
check "429 twice" 1 2 "3" "could not answer (429)" 429:3 "$by_digest"
check "429 for too long: no wait" 1 1 "" "could not answer (429)" 429:300 "$by_digest"
for s in 400 401 403 404 302; do
	check "$s fails, also with both on warn" 1 1 "" "::error::" "$s" "$by_digest" AFFECTRA_ON_ERROR=warn AFFECTRA_ON_UNKNOWN=warn
done
check "an answer that isn't Affectra's fails" 1 1 "" "no verdict" html "$by_digest" AFFECTRA_ON_ERROR=warn AFFECTRA_ON_UNKNOWN=warn

[ "$failures" = 0 ] || {
	echo "$failures failed"
	exit 1
}
echo "all passed"
