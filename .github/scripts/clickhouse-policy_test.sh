#!/usr/bin/env bash
# Tests for clickhouse-policy.sh. Run: bash .github/scripts/clickhouse-policy_test.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="${here}/clickhouse-policy.sh"
pass=0
fail=0

# A stub `gh` stands in for GitHub. It logs its arguments, then answers:
#   .../releases?per_page=100&page=N   -> the file $FAKE_DIR/releases-N (upstream
#                                         release tag names; nothing if absent)
#   .../git/matching-refs/tags/vX.Y.   -> the lines of $FAKE_DIR/tags (this
#                                         repo's tag refs) that start with it
# The real calls pass --jq; the stub prints what jq would have left.
# FAKE_GH_FAIL=releases|tags makes that kind of call fail.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "${work}/bin" "${work}/fake"
cat >"${work}/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALLS"
url="$2"
[ "$1" = "api" ] && [ "$2" = "--paginate" ] && url="$3"
case "$url" in
  */releases\?per_page=100\&page=*)
    [ "${FAKE_GH_FAIL:-}" = "releases" ] && exit 1
    f="${FAKE_DIR}/releases-${url##*page=}"
    [ -f "$f" ] && cat "$f"
    exit 0
    ;;
  */git/matching-refs/tags/*)
    [ "${FAKE_GH_FAIL:-}" = "tags" ] && exit 1
    prefix="refs/tags/${url##*/matching-refs/tags/}"
    while read -r ref; do
      case "$ref" in "$prefix"*) echo "$ref" ;; esac
    done <"${FAKE_DIR}/tags"
    exit 0
    ;;
esac
echo "stub gh: unexpected call: $*" >&2
exit 1
STUB
chmod +x "${work}/bin/gh"
export GH_CALLS="${work}/calls" FAKE_DIR="${work}/fake"

policy="${work}/policy.env"
dockerfile="${work}/Dockerfile"
body="${work}/body.md"

# setup LATEST LTS DOCKER: the repo's current state, with comments and other
# lines around the values to check they survive an --apply.
setup() {
  printf '# newest\nLATEST_VERSION="%s"\n\n# lts\nLTS_VERSIONS="%s"\n' "$1" "$2" >"$policy"
  # shellcheck disable=SC2016  # the Dockerfile's own ${CH_VERSION}, kept literal
  printf '# base\nARG CH_VERSION=%s\n\nFROM x:${CH_VERSION}-alpine\nARG CH_VERSION\n' "$3" >"$dockerfile"
  rm -f "$body"
}

# upstream TAG...: upstream's releases, all on page 1.
upstream() {
  rm -f "${FAKE_DIR}"/releases-*
  printf '%s\n' "$@" >"${FAKE_DIR}/releases-1"
}

# repo_tags TAG...: this repo's existing tags.
repo_tags() {
  : >"${FAKE_DIR}/tags"
  local t
  for t in "$@"; do echo "refs/tags/${t}" >>"${FAKE_DIR}/tags"; done
}

gh_fail=""

# run [--apply] -> sets $out, $err, $rc, $gh_calls
run() {
  local errfile
  errfile="$(mktemp)"
  : >"$GH_CALLS"
  out="$(GITHUB_REPOSITORY=sakiladb/clickhouse POLICY_FILE="$policy" DOCKERFILE="$dockerfile" \
    BODY_FILE="$body" FAKE_GH_FAIL="$gh_fail" PATH="${work}/bin:${PATH}" bash "$script" "$@" 2>"$errfile")"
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

# in_body TEXT -> yes/no
in_body() { grep -qF -- "$1" "$body" 2>/dev/null && echo yes || echo no; }
file_sum() { cksum <"$1"; }

# Upstream as of late 2026, trimmed: several patch releases per version.
now=(v26.11.5.8-stable v26.10.16.15-stable v26.8.50.9-lts v26.3.74.3-lts
  v26.11.4.11-stable v26.9.3.2-stable v26.8.49.1-lts v25.8.20.4-lts v25.3.14.1-lts
  v25.12.1.1-stable v24.8.30.2-lts v24.3.18.7-lts)

# --- nothing to do ---

setup 26.11 "26.8 26.3 25.8 25.3" 26.11
upstream "${now[@]}"
repo_tags v25.0.4
before="$(file_sum "$policy")$(file_sum "$dockerfile")"
run --apply
expect "up to date: exit" 0 "$rc"
expect "up to date: changed" false "$(get changed)"
expect "up to date: latest_version" 26.11 "$(get latest_version)"
expect "up to date: lts_versions" "26.8 26.3 25.8 25.3" "$(get lts_versions)"
expect "up to date: release_versions" "" "$(get release_versions)"
expect "up to date: files untouched" "$before" "$(file_sum "$policy")$(file_sum "$dockerfile")"
expect "up to date: no body written" no "$([ -e "$body" ] && echo yes || echo no)"

# Old LTS that upstream still lists (24.8, 24.3) are not added: only LTS newer
# than the list's newest entry are, so a dropped entry stays dropped.
setup 26.11 "26.8 26.3" 26.11
run --apply
expect "dropped old LTS stay dropped: changed" false "$(get changed)"
expect "dropped old LTS stay dropped: lts_versions" "26.8 26.3" "$(get lts_versions)"

# --- a new newest release ---

setup 26.11 "26.8 26.3 25.8 25.3" 26.11
upstream v26.12.1.5-stable "${now[@]}"
repo_tags v25.0.4 v26.11.0 v26.8.0
run --apply
expect "new newest: exit" 0 "$rc"
expect "new newest: changed" true "$(get changed)"
expect "new newest: latest_version" 26.12 "$(get latest_version)"
expect "new newest: lts_versions" "26.8 26.3 25.8 25.3" "$(get lts_versions)"
expect "new newest: release_versions" 26.12 "$(get release_versions)"
expect "new newest: title" "clickhouse 26.12 is now the newest" "$(get title)"
expect "new newest: policy LATEST_VERSION" 'LATEST_VERSION="26.12"' "$(grep '^LATEST_VERSION=' "$policy")"
expect "new newest: policy LTS_VERSIONS" 'LTS_VERSIONS="26.8 26.3 25.8 25.3"' "$(grep '^LTS_VERSIONS=' "$policy")"
expect "new newest: policy keeps its other lines" 5 "$(wc -l <"$policy" | tr -d ' ')"
expect "new newest: Dockerfile default" "ARG CH_VERSION=26.12" "$(grep '^ARG CH_VERSION=' "$dockerfile")"
expect "new newest: Dockerfile bare ARG kept" 1 "$(grep -c '^ARG CH_VERSION$' "$dockerfile")"
expect "new newest: Dockerfile keeps its other lines" 5 "$(wc -l <"$dockerfile" | tr -d ' ')"
expect "new newest: body has the tag command" yes \
  "$(in_body 'git tag v26.12.0 && git push origin v26.12.0   # publishes :26.12, latest')"
expect "new newest: body has no command for existing versions" no "$(in_body 'git tag v26.8')"
expect "new newest: body says merging publishes nothing" yes "$(in_body 'Merging this publishes nothing')"
expect "new newest: body explains the build check" yes "$(in_body 'gh workflow run docker-publish.yml --ref bot/clickhouse-policy')"
expect "new newest: only the introduced version's tags are looked up" \
  "api --paginate repos/sakiladb/clickhouse/git/matching-refs/tags/v26.12. --jq .[].ref" \
  "$(printf '%s\n' "$gh_calls" | grep matching-refs)"

# Running again on the result is a no-op.
run --apply
expect "second run: changed" false "$(get changed)"

# Without --apply nothing is written, but the proposal is the same.
setup 26.11 "26.8 26.3 25.8 25.3" 26.11
before="$(file_sum "$policy")$(file_sum "$dockerfile")"
run
expect "dry run: changed" true "$(get changed)"
expect "dry run: latest_version" 26.12 "$(get latest_version)"
expect "dry run: files untouched" "$before" "$(file_sum "$policy")$(file_sum "$dockerfile")"

# Versions sort numerically: 26.10 beats 26.9, 27.1 beats 26.12.
setup 26.8 "26.8 26.3" 26.8
upstream v26.9.3.2-stable v26.10.1.1-stable v26.8.2.2-lts
run
expect "26.10 > 26.9: latest_version" 26.10 "$(get latest_version)"
upstream v26.12.3.2-stable v27.1.1.1-stable
run
expect "27.1 > 26.12: latest_version" 27.1 "$(get latest_version)"

# --- a new LTS ---

# 27.3 is both the newest release and a new LTS.
setup 27.2 "26.8 26.3 25.8 25.3" 27.2
upstream v27.3.1.9-lts v27.2.4.4-stable v26.8.60.1-lts
repo_tags v27.2.0 v26.8.0
run --apply
expect "new LTS: changed" true "$(get changed)"
expect "new LTS: latest_version" 27.3 "$(get latest_version)"
expect "new LTS: lts_versions" "27.3 26.8 26.3 25.8 25.3" "$(get lts_versions)"
expect "new LTS: release_versions" 27.3 "$(get release_versions)"
expect "new LTS: title" "clickhouse 27.3 is now the newest; add LTS 27.3" "$(get title)"
expect "new LTS: policy LTS_VERSIONS" 'LTS_VERSIONS="27.3 26.8 26.3 25.8 25.3"' "$(grep '^LTS_VERSIONS=' "$policy")"
expect "new LTS: one command, all three tags" yes \
  "$(in_body 'git tag v27.3.0 && git push origin v27.3.0   # publishes :27.3, :27, latest')"

# The LTS is noticed late: a newer monthly is already out. Two commands.
setup 27.2 "26.8 26.3" 27.2
upstream v27.4.1.2-stable v27.3.5.9-lts v27.2.4.4-stable
repo_tags v27.2.0
run --apply
expect "late LTS: latest_version" 27.4 "$(get latest_version)"
expect "late LTS: lts_versions" "27.3 26.8 26.3" "$(get lts_versions)"
expect "late LTS: release_versions" "27.4 27.3" "$(get release_versions)"
expect "late LTS: newest command" yes "$(in_body 'git tag v27.4.0 && git push origin v27.4.0   # publishes :27.4, latest')"
expect "late LTS: LTS command" yes "$(in_body 'git tag v27.3.0 && git push origin v27.3.0   # publishes :27.3, :27')"

# The second LTS of a year takes the year tag; both LTS of a year at once.
setup 27.7 "27.3 26.8" 27.7
upstream v27.8.1.1-lts v27.7.2.2-stable v27.3.9.9-lts
repo_tags v27.7.0 v27.3.0
run --apply
expect "27.8: lts_versions" "27.8 27.3 26.8" "$(get lts_versions)"
expect "27.8: command moves the year tag" yes \
  "$(in_body 'git tag v27.8.0 && git push origin v27.8.0   # publishes :27.8, :27, latest')"
setup 26.11 "26.8 26.3" 26.11
upstream v27.9.1.1-stable v27.8.1.1-lts v27.3.9.9-lts
repo_tags
run --apply
expect "two new LTS: lts_versions" "27.8 27.3 26.8 26.3" "$(get lts_versions)"
expect "two new LTS: release_versions" "27.9 27.8 27.3" "$(get release_versions)"
expect "two new LTS: 27.8 gets the year tag" yes "$(in_body '# publishes :27.8, :27')"
expect "two new LTS: 27.3 doesn't" yes "$(in_body 'v27.3.0   # publishes :27.3')"
expect "two new LTS: 27.3 doesn't (2)" no "$(in_body '# publishes :27.3, :27')"

# An LTS release that upstream first tagged -stable becomes an LTS entry once
# an -lts tag appears, without a new tag command if it was already released.
setup 27.3 "26.8 26.3" 27.3
upstream v27.3.2.1-lts v27.3.1.1-stable
repo_tags v27.3.0
run --apply
expect "stable then lts: changed" true "$(get changed)"
expect "stable then lts: lts_versions" "27.3 26.8 26.3" "$(get lts_versions)"
expect "stable then lts: release_versions" "" "$(get release_versions)"
expect "stable then lts: title" "add clickhouse LTS 27.3" "$(get title)"
expect "stable then lts: body says nothing to tag" yes "$(in_body 'Nothing to tag')"

# A version that already has any vYY.M.* tag needs no command; v26.1.0 doesn't
# count as a tag for 26.12, nor v26.12.0 for 26.1.
setup 26.11 "26.8 26.3" 26.11
upstream v26.12.1.5-stable
repo_tags v26.12.3
run --apply
expect "already tagged: release_versions" "" "$(get release_versions)"
setup 26.11 "26.8 26.3" 26.11
repo_tags v26.1.0
run
expect "v26.1.0 is not a 26.12 tag: release_versions" 26.12 "$(get release_versions)"

# --- entries are never removed, and nothing moves backwards ---

# Upstream no longer lists 25.x at all: the entries stay.
setup 26.11 "26.8 26.3 25.8 25.3" 26.11
upstream v26.11.5.8-stable v26.8.50.9-lts
run --apply
expect "old entries stay: changed" false "$(get changed)"
expect "old entries stay: lts_versions" "26.8 26.3 25.8 25.3" "$(get lts_versions)"

# Upstream's newest is older than ours (a partial listing): keep ours.
setup 26.11 "26.8 26.3" 26.11
upstream v26.10.16.15-stable v26.8.50.9-lts
run --apply
expect "no downgrade: exit" 0 "$rc"
expect "no downgrade: changed" false "$(get changed)"
expect "no downgrade: latest_version" 26.11 "$(get latest_version)"
expect "no downgrade: warns" yes "$(case "$err" in *"::warning::"*) echo yes ;; *) echo no ;; esac)"

# --- tidying: an unsorted list or a stale Dockerfile default is a change ---

setup 26.11 "26.3 26.8 25.8" 26.11
upstream "${now[@]}"
run --apply
expect "unsorted list: changed" true "$(get changed)"
expect "unsorted list: lts_versions" "26.8 26.3 25.8" "$(get lts_versions)"
expect "unsorted list: release_versions" "" "$(get release_versions)"
setup 26.11 "26.8 26.3" 26.10
run --apply
expect "stale Dockerfile: changed" true "$(get changed)"
expect "stale Dockerfile: fixed" "ARG CH_VERSION=26.11" "$(grep '^ARG CH_VERSION=' "$dockerfile")"
expect "stale Dockerfile: title" "clickhouse policy: tidy to newest 26.11, LTS 26.8 26.3" "$(get title)"

# --- what counts as an upstream release ---

# Only vA.B.C.D-stable / -lts tags count: no -testing, -prestable, -new or odd tags.
setup 26.11 "26.8 26.3" 26.11
upstream v27.1.1.1-testing v26.12.1.1-prestable v27.2.1.1-new v27.5-stable 27.6.1.1-stable \
  v27.7.1.1-stable-extra v27.3.1.1-LTS v26.11.5.8-stable
run
expect "non-release tags ignored: changed" false "$(get changed)"
expect "non-release tags ignored: latest_version" 26.11 "$(get latest_version)"

# Releases are read across pages, until an empty one.
setup 26.11 "26.8 26.3" 26.11
upstream v26.11.5.8-stable
echo v26.12.1.1-stable >"${FAKE_DIR}/releases-2"
echo v27.3.1.1-lts >"${FAKE_DIR}/releases-3"
echo v27.4.1.1-stable >"${FAKE_DIR}/releases-5" # after the empty page 4: never read
run
expect "pagination: latest_version" 27.3 "$(get latest_version)"
expect "pagination: lts_versions" "27.3 26.8 26.3" "$(get lts_versions)"
expect "pagination: stops at the first empty page" 4 "$(printf '%s\n' "$gh_calls" | grep -c '/releases?')"
expect "pagination: reads upstream's releases" \
  "api repos/ClickHouse/ClickHouse/releases?per_page=100&page=1 --jq .[] | select((.draft or .prerelease) | not) | .tag_name" \
  "$(printf '%s\n' "$gh_calls" | head -n 1)"

# --- failures propose nothing ---

setup 26.11 "26.8 26.3" 26.10
upstream "${now[@]}"
before="$(file_sum "$policy")$(file_sum "$dockerfile")"
gh_fail=releases
run --apply
expect "upstream unreadable: exit" 1 "$rc"
expect "upstream unreadable: ::error::" yes "$(case "$err" in *"::error::could not read releases"*) echo yes ;; *) echo no ;; esac)"
expect "upstream unreadable: no outputs" "" "$out"
expect "upstream unreadable: files untouched" "$before" "$(file_sum "$policy")$(file_sum "$dockerfile")"
gh_fail=""
upstream
run --apply
expect "no upstream releases: exit" 1 "$rc"
upstream v27.1.1.1-testing not-a-tag
run --apply
expect "no usable upstream tags: exit" 1 "$rc"
expect "no usable upstream tags: files untouched" "$before" "$(file_sum "$policy")$(file_sum "$dockerfile")"

setup 26.11 "26.8 26.3" 26.11
upstream v26.12.1.5-stable
gh_fail=tags
before="$(file_sum "$policy")$(file_sum "$dockerfile")"
run --apply
expect "repo tags unreadable: exit" 1 "$rc"
expect "repo tags unreadable: files untouched" "$before" "$(file_sum "$policy")$(file_sum "$dockerfile")"
gh_fail=""

setup 26.11 "26.8 26.3" 26.11
upstream "${now[@]}"
printf 'LTS_VERSIONS="26.8"\n' >"$policy"
run --apply
expect "policy without LATEST_VERSION: exit" 1 "$rc"
printf 'LATEST_VERSION="26.11"\nLTS_VERSIONS="26.8,26.3"\n' >"$policy"
run --apply
expect "policy with a malformed LTS_VERSIONS: exit" 1 "$rc"
setup 26.11 "26.8 26.3" 26.11
printf 'FROM x\n' >"$dockerfile"
run --apply
expect "Dockerfile without the ARG default: exit" 1 "$rc"
setup 26.11 "26.8 26.3" 26.11
run --frobnicate
expect "unknown argument: exit" 2 "$rc"

echo "clickhouse-policy_test: ${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
