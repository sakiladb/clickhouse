#!/usr/bin/env bash
# Tests for resolve-version.sh. Run: bash .github/scripts/resolve-version_test.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="${here}/resolve-version.sh"
pass=0
fail=0

# A stub `gh` stands in for the default branch: it logs its arguments and
# prints a policy file made of $FAKE_LATEST_LINE and $FAKE_LTS_LINE (a release
# reads both with `gh api`). FAKE_GH_FAIL=1 makes it fail.
stubdir="$(mktemp -d)"
trap 'rm -rf "$stubdir"' EXIT
cat >"${stubdir}/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALLS"
[ -n "${FAKE_GH_FAIL:-}" ] && exit 1
printf '# policy\n%s\n\n# lts\n%s\n' "$FAKE_LATEST_LINE" "$FAKE_LTS_LINE"
STUB
chmod +x "${stubdir}/gh"
export GH_CALLS="${stubdir}/calls"

# The checked-out commit's own policy file. It names 26.10 as newest (and has a
# different LTS list), so a test can tell it apart from the default branch's.
local_policy="${stubdir}/local-policy.env"
printf 'LATEST_VERSION="26.10"\nLTS_VERSIONS="26.3 25.8"\n' >"$local_policy"

# What the default branch says; tests override these.
default_latest=26.11
default_lts="26.8 26.3 25.8 25.3"
latest_line=""
lts_line=""
gh_fail=""

# run EVENT REF_TYPE REF_NAME INPUT_VERSION -> sets $out, $err, $rc and
# $gh_calls (the stub's argument log, empty if gh was never called). IS_RELEASE
# is computed the way the workflow's env expression does:
#   github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')
run() {
  local errfile is_release=false
  if [ "$1" = "push" ] && [ "$2" = "tag" ]; then
    case "$3" in v*) is_release=true ;; esac
  fi
  errfile="$(mktemp)"
  : >"$GH_CALLS"
  out="$(IS_RELEASE="$is_release" REF_TYPE="$2" REF_NAME="$3" INPUT_VERSION="$4" \
    GITHUB_REPOSITORY=sakiladb/clickhouse DEFAULT_BRANCH=master POLICY_FILE="$local_policy" \
    FAKE_LATEST_LINE="${latest_line:-LATEST_VERSION=\"${default_latest}\"}" \
    FAKE_LTS_LINE="${lts_line:-LTS_VERSIONS=\"${default_lts}\"}" FAKE_GH_FAIL="$gh_fail" \
    PATH="${stubdir}:${PATH}" bash "$script" 2>"$errfile")"
  rc=$?
  err="$(cat "$errfile")"
  gh_calls="$(cat "$GH_CALLS")"
  rm -f "$errfile"
}

get() { printf '%s\n' "$out" | sed -n "s/^$1=//p"; }

expect() {
  local desc="$1" want="$2" got="$3"
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
  else
    echo "FAIL: ${desc}: want '${want}', got '${got}'"
    fail=$((fail + 1))
  fi
}

has_error() { case "$err" in *"::error::$1"*) echo yes ;; *) echo no ;; esac; }

# expect_release DESC TAG VERSION IS_LATEST YEAR_TAG
expect_release() {
  run push tag "$2" ""
  expect "$1: exit" 0 "$rc"
  expect "$1: version" "$3" "$(get version)"
  expect "$1: is_latest" "$4" "$(get is_latest)"
  expect "$1: year_tag" "$5" "$(get year_tag)"
}

# --- releases: which tags each one gets ---

expect_release "newest (non-LTS)" v26.11.0 26.11 true ""
expect_release "newest LTS of 26" v26.8.0 26.8 false 26
expect_release "older LTS of 26" v26.3.0 26.3 false ""
expect_release "newest LTS of 25" v25.8.0 25.8 false 25
expect_release "older LTS of 25" v25.3.0 25.3 false ""
expect_release "a later patch gets the same tags" v26.8.7 26.8 false 26

# The year tag follows the LTS list, whatever its order.
default_lts="25.3 26.3 25.8 26.8"
expect_release "unsorted list, 26.8" v26.8.0 26.8 false 26
expect_release "unsorted list, 26.3" v26.3.0 26.3 false ""
default_lts="26.8 26.3 25.8 25.3"

# Before a year's .8 exists, its .3 holds the year tag; once .8 is listed it
# moves, and .3 can't take it back.
default_latest=27.4
default_lts="27.3 26.8 26.3"
expect_release "27.3 is 27's only LTS" v27.3.0 27.3 false 27
default_latest=27.9
default_lts="27.8 27.3 26.8 26.3"
expect_release "27.8 takes the year tag" v27.8.0 27.8 false 27
expect_release "27.3 re-released later" v27.3.1 27.3 false ""
default_latest=26.11
default_lts="26.8 26.3 25.8 25.3"

# The newest release being an LTS gets everything.
default_latest=27.3
default_lts="27.3 26.8 26.3"
expect_release "newest is an LTS" v27.3.0 27.3 true 27
# The newest release being a .3 or .8 that isn't in LTS_VERSIONS gets no year tag.
default_lts="26.8 26.3"
expect_release "newest, not (yet) listed as LTS" v27.3.0 27.3 true ""
default_latest=26.11
default_lts="26.8 26.3 25.8 25.3"

# Versions sort numerically: 26.10 is newer than 26.8.
default_lts="26.10 26.8"
expect_release "26.10 outranks 26.8" v26.10.0 26.10 false 26
expect_release "26.8 is outranked by 26.10" v26.8.0 26.8 false ""
default_lts="26.8 26.3 25.8 25.3"

# --- the allowed-version gate ---

run push tag v26.10.0 ""
expect "v26.10.0 rejected" 1 "$rc"
expect "v26.10.0 error names the gate" yes "$(has_error "ClickHouse 26.10 is not a published release")"
expect "v26.10.0 emits no version" "" "$(get version)"
run push tag v26.9.0 ""
expect "v26.9.0 rejected" 1 "$rc"
run push tag v24.8.0 ""
expect "v24.8.0 (an LTS not in the list) rejected" 1 "$rc"
# The legacy scheme's tags (v25.0.x built whatever was newest) are rejected too.
run push tag v25.0.5 ""
expect "v25.0.5 rejected" 1 "$rc"
# The gate uses the default branch's list, not the tagged commit's: the local
# policy file names 26.10 as newest, the default branch doesn't.
run push tag v26.10.1 ""
expect "local policy can't let 26.10 through" 1 "$rc"

# --- build-only runs: any version, no moving tags, no gh ---

run workflow_dispatch branch master 26.10
expect "dispatch 26.10: exit" 0 "$rc"
expect "dispatch 26.10: version" 26.10 "$(get version)"
expect "dispatch 26.10: is_latest" false "$(get is_latest)"
expect "dispatch 26.10: year_tag" "" "$(get year_tag)"
expect "dispatch never calls gh" "" "$gh_calls"
run workflow_dispatch branch master 26.8
expect "dispatch 26.8: version" 26.8 "$(get version)"
expect "dispatch 26.8: year_tag" "" "$(get year_tag)"
run workflow_dispatch branch master 26.11
expect "dispatch 26.11: is_latest" false "$(get is_latest)"
run workflow_dispatch branch master 24.3
expect "dispatch of an unlisted version builds" 0 "$rc"

# Branch pushes and PRs build the checked-out policy file's LATEST_VERSION.
run push branch master ""
expect "branch push: exit" 0 "$rc"
expect "branch push: version" 26.10 "$(get version)"
expect "branch push: is_latest" false "$(get is_latest)"
expect "branch push: year_tag" "" "$(get year_tag)"
expect "branch push never calls gh" "" "$gh_calls"
run pull_request branch 13/merge ""
expect "pull_request: version" 26.10 "$(get version)"
expect "pull_request: is_latest" false "$(get is_latest)"
expect "pull_request never calls gh" "" "$gh_calls"
run workflow_dispatch branch bot/clickhouse-policy ""
expect "dispatch on a branch, blank input: version" 26.10 "$(get version)"

# A manual run started on a tag ref is not a release: the input wins, nothing
# moves, and without an input the tag only picks the version.
run workflow_dispatch tag v26.8.0 26.10
expect "dispatch on tag, input 26.10: version" 26.10 "$(get version)"
expect "dispatch on tag, input 26.10: year_tag" "" "$(get year_tag)"
run workflow_dispatch tag v26.8.0 ""
expect "dispatch on tag, blank input: version" 26.8 "$(get version)"
expect "dispatch on tag, blank input: year_tag" "" "$(get year_tag)"
expect "dispatch on tag, blank input: is_latest" false "$(get is_latest)"
expect "dispatch on tag never calls gh" "" "$gh_calls"
run workflow_dispatch tag v26.11.0 ""
expect "dispatch on newest tag: is_latest" false "$(get is_latest)"

# A release ignores the manual input: the version always comes from the tag.
run push tag v26.8.0 26.11
expect "release ignores input: version" 26.8 "$(get version)"
expect "release ignores input: is_latest" false "$(get is_latest)"

# --- input validation ---

run workflow_dispatch branch master "26"
expect "input without a minor rejected" 1 "$rc"
run workflow_dispatch branch master "26.8.1"
expect "input with a patch rejected" 1 "$rc"
run workflow_dispatch branch master "26.8;rm -rf /"
expect "input with shell metachars rejected" 1 "$rc"
expect "rejection prints ::error::" yes "$(has_error "invalid ClickHouse version")"
run workflow_dispatch branch master "latest"
expect "non-numeric input rejected" 1 "$rc"

# --- the policy is read from the default branch, on a release only ---

run push tag v26.11.0 ""
expect "release reads the policy file from the default branch" \
  "api repos/sakiladb/clickhouse/contents/${local_policy}?ref=master -H Accept: application/vnd.github.raw" \
  "$gh_calls"

# The default branch has moved on (26.12 is newest): re-releasing 26.11 from
# here is no longer allowed at all, and an LTS re-release can't take latest.
default_latest=26.12
run push tag v26.11.1 ""
expect "default branch says 26.12: v26.11 rejected" 1 "$rc"
expect_release "default branch says 26.12: v26.8" v26.8.1 26.8 false 26
run push tag v26.12.0 ""
expect "default branch says 26.12: v26.12 is_latest" true "$(get is_latest)"
default_latest=26.11

# A release fails if the default branch's policy can't be read or parsed.
gh_fail=1
run push tag v26.11.0 ""
expect "gh failure fails the release" 1 "$rc"
expect "gh failure prints ::error::" yes "$(has_error "could not read LATEST_VERSION")"
expect "gh failure emits no outputs" "" "$out"
gh_fail=""
latest_line='SOMETHING_ELSE="26.11"'
run push tag v26.11.0 ""
expect "missing LATEST_VERSION fails the release" 1 "$rc"
latest_line='LATEST_VERSION=""'
run push tag v26.11.0 ""
expect "empty LATEST_VERSION fails the release" 1 "$rc"
latest_line='LATEST_VERSION="26"'
run push tag v26.11.0 ""
expect "year-only LATEST_VERSION fails the release" 1 "$rc"
latest_line='LATEST_VERSION="26.11 26.10"'
run push tag v26.11.0 ""
expect "two-valued LATEST_VERSION fails the release" 1 "$rc"
latest_line='LATEST_VERSION=26.11'
run push tag v26.11.0 ""
expect "unquoted LATEST_VERSION fails the release" 1 "$rc"
latest_line=$'LATEST_VERSION="26.11"\nLATEST_VERSION="26.10"'
run push tag v26.11.0 ""
expect "duplicated LATEST_VERSION fails the release" 1 "$rc"
latest_line=""

lts_line='SOMETHING_ELSE="26.8"'
run push tag v26.11.0 ""
expect "missing LTS_VERSIONS fails even the newest release" 1 "$rc"
expect "missing LTS_VERSIONS prints ::error::" yes "$(has_error "could not read LTS_VERSIONS")"
lts_line='LTS_VERSIONS=""'
run push tag v26.8.0 ""
expect "empty LTS_VERSIONS fails the release" 1 "$rc"
lts_line='LTS_VERSIONS="26.8, 26.3"'
run push tag v26.8.0 ""
expect "comma-separated LTS_VERSIONS fails the release" 1 "$rc"
lts_line='LTS_VERSIONS="26.8 26"'
run push tag v26.8.0 ""
expect "LTS_VERSIONS with a year-only entry fails the release" 1 "$rc"
lts_line=""

# A build-only run doesn't need the default branch at all.
gh_fail=1
run push branch master ""
expect "branch push with gh down: exit" 0 "$rc"
run workflow_dispatch tag v26.8.0 26.10
expect "dispatch with gh down: exit" 0 "$rc"
gh_fail=""

# A build-only run fails if the checked-out policy file is unusable.
printf 'LTS_VERSIONS="26.8"\n' >"$local_policy"
run push branch master ""
expect "branch push without a local LATEST_VERSION fails" 1 "$rc"

# --- the repo's own policy file parses ---

repo_policy="${here}/../clickhouse-policy.env"
out="$(IS_RELEASE=false REF_TYPE=branch REF_NAME=master INPUT_VERSION="" POLICY_FILE="$repo_policy" bash "$script" 2>/dev/null)"
expect "repo policy file: exit" 0 "$?"
expect "repo policy file: version is YY.M" yes \
  "$(get version | grep -Eqx '[0-9]+\.[0-9]+' && echo yes || echo no)"
expect "repo policy file: Dockerfile default matches LATEST_VERSION" "ARG CH_VERSION=$(get version)" \
  "$(grep '^ARG CH_VERSION=' "${here}/../../Dockerfile")"

echo "resolve-version_test: ${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
