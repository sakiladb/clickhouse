#!/usr/bin/env bash
# Compare this repo's release policy (.github/clickhouse-policy.env) with what
# upstream ClickHouse has released, and say what should change.
#
# Usage: clickhouse-policy.sh [--apply]
#
# Prints GITHUB_OUTPUT lines on stdout:
#
#   changed=          true if anything below differs from the checked-out files
#   latest_version=   desired LATEST_VERSION
#   lts_versions=     desired LTS_VERSIONS
#   release_versions= versions this change introduces that have no vYY.M.* tag
#                     in this repo yet (space-separated, newest first)
#   title=            a one-line summary of the change (commit / PR title)
#
# With --apply it also rewrites the policy file and the Dockerfile's
# `ARG CH_VERSION=` default. If BODY_FILE is set and something changed, it
# writes a pull request description there. Without --apply nothing is written
# but BODY_FILE: a read-only "what would it propose" run.
#
# Env: GITHUB_REPOSITORY and GH_TOKEN (for `gh api`). Optional: POLICY_FILE,
# DOCKERFILE (paths), UPSTREAM_REPO, UPSTREAM_PAGES (pages of 100 releases to
# read; upstream ships several hundred a year across its supported branches),
# BRANCH (the bump branch, only named in the description).
#
# Upstream release tags look like v26.8.3.14-lts and v26.11.2.5-stable; drafts
# and prereleases are skipped.
#
#   LATEST_VERSION  the highest YY.M with a -stable or -lts release. Never moves
#                   backwards: if upstream somehow reports less, it is kept.
#   LTS_VERSIONS    the current list plus every upstream -lts YY.M newer than
#                   the list's newest entry, sorted newest first. Entries are
#                   never removed, and nothing older than the newest entry is
#                   added, so an old LTS a human dropped stays dropped.
#   Dockerfile      `ARG CH_VERSION=` follows LATEST_VERSION.
#
# Fails without proposing anything if upstream can't be read or returns no
# usable release tags.
#
# Tested by clickhouse-policy_test.sh.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=.github/scripts/policy-lib.sh
. "${here}/policy-lib.sh"

apply=false
case "${1:-}" in
  "") ;;
  --apply) apply=true ;;
  *)
    echo "usage: $0 [--apply]" >&2
    exit 2
    ;;
esac

policy_path="${POLICY_FILE:-.github/clickhouse-policy.env}"
dockerfile="${DOCKERFILE:-Dockerfile}"
upstream_repo="${UPSTREAM_REPO:-ClickHouse/ClickHouse}"
upstream_pages="${UPSTREAM_PAGES:-5}"
branch="${BRANCH:-bot/clickhouse-policy}"

fail() {
  echo "::error::$*" >&2
  exit 1
}

# Versions on stdin (separated by spaces or newlines) -> unique, newest first,
# on one line.
sort_versions() {
  local v
  tr ' ' '\n' | while read -r v; do
    if [ -n "$v" ]; then
      echo "$(version_key "$v") $v"
    fi
  done | sort -rnu | cut -d' ' -f2 | paste -sd' ' -
}

# --- what the repo says now ---

cur_latest="$(policy_value LATEST_VERSION <"$policy_path")" || cur_latest=""
cur_lts="$(policy_value LTS_VERSIONS <"$policy_path")" || cur_lts=""
valid_version "$cur_latest" || fail "could not read LATEST_VERSION from ${policy_path}"
valid_version_list "$cur_lts" || fail "could not read LTS_VERSIONS from ${policy_path}"
cur_docker="$(sed -n 's/^ARG CH_VERSION=\([0-9.]*\)[[:space:]]*$/\1/p' "$dockerfile")" || cur_docker=""
valid_version "$cur_docker" || fail "could not read the ARG CH_VERSION default from ${dockerfile}"

# --- what upstream has released ---

# "YY.M kind" per release, kind being stable or lts.
upstream=""
page=1
while [ "$page" -le "$upstream_pages" ]; do
  tags="$(gh api "repos/${upstream_repo}/releases?per_page=100&page=${page}" \
    --jq '.[] | select((.draft or .prerelease) | not) | .tag_name')" ||
    fail "could not read releases from ${upstream_repo} (page ${page})"
  [ -z "$tags" ] && break
  upstream="${upstream}$(printf '%s\n' "$tags" |
    sed -n -E 's/^v([0-9]+\.[0-9]+)\.[0-9]+\.[0-9]+-(stable|lts)$/\1 \2/p')"$'\n'
  page=$((page + 1))
done
up_all="$(printf '%s' "$upstream" | cut -d' ' -f1 | sort_versions)"
up_lts="$(printf '%s' "$upstream" | sed -n 's/ lts$//p' | sort_versions)"
[ -n "$up_all" ] || fail "no -stable or -lts release tags found in ${upstream_repo}"
echo "Upstream releases seen: ${up_all}" >&2
echo "Upstream LTS seen: ${up_lts:-none}" >&2

# --- what the policy should be ---

new_latest="${up_all%% *}"
if [ "$(version_key "$new_latest")" -lt "$(version_key "$cur_latest")" ]; then
  echo "::warning::upstream's newest (${new_latest}) is older than LATEST_VERSION (${cur_latest}); keeping ${cur_latest}" >&2
  new_latest="$cur_latest"
fi

newest_lts="$(echo "$cur_lts" | sort_versions)"
newest_lts="${newest_lts%% *}"
added_lts=""
for v in $up_lts; do
  if [ "$(version_key "$v")" -gt "$(version_key "$newest_lts")" ]; then
    added_lts="${added_lts:+${added_lts} }${v}"
  fi
done
new_lts="$(echo "$cur_lts $added_lts" | sort_versions)"

changed=false
if [ "$new_latest" != "$cur_latest" ] || [ "$new_lts" != "$cur_lts" ] || [ "$cur_docker" != "$new_latest" ]; then
  changed=true
fi

# --- which of the versions this introduces still need a release tag ---

introduced="$added_lts"
if [ "$new_latest" != "$cur_latest" ]; then
  introduced="${new_latest} ${introduced}"
fi
introduced="$(echo "$introduced" | sort_versions)"
release_versions=""
for v in $introduced; do
  # The trailing dot keeps v26.1. from matching v26.11.0.
  refs="$(gh api --paginate "repos/${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}/git/matching-refs/tags/v${v}." \
    --jq '.[].ref')" || fail "could not read the v${v}.* tags of ${GITHUB_REPOSITORY}"
  if [ -z "$refs" ]; then
    release_versions="${release_versions:+${release_versions} }${v}"
  fi
done

title="clickhouse policy: no change"
if [ "$new_latest" != "$cur_latest" ]; then
  title="clickhouse ${new_latest} is now the newest"
  [ -n "$added_lts" ] && title="${title}; add LTS ${added_lts}"
elif [ -n "$added_lts" ]; then
  title="add clickhouse LTS ${added_lts}"
elif [ "$changed" = "true" ]; then
  title="clickhouse policy: tidy to newest ${new_latest}, LTS ${new_lts}"
fi

# --- write ---

# replace FILE SED_EXPR: edit in place, portably.
replace() {
  local tmp
  tmp="$(mktemp)"
  sed "$2" "$1" >"$tmp"
  cat "$tmp" >"$1"
  rm -f "$tmp"
}

if [ "$changed" = "true" ] && [ "$apply" = "true" ]; then
  replace "$policy_path" "s/^LATEST_VERSION=.*\$/LATEST_VERSION=\"${new_latest}\"/"
  replace "$policy_path" "s/^LTS_VERSIONS=.*\$/LTS_VERSIONS=\"${new_lts}\"/"
  replace "$dockerfile" "s/^ARG CH_VERSION=.*\$/ARG CH_VERSION=${new_latest}/"
fi

if [ "$changed" = "true" ] && [ -n "${BODY_FILE:-}" ]; then
  {
    echo "Upstream [ClickHouse](https://github.com/${upstream_repo}/releases) has moved on. This brings the release policy in line with it."
    echo
    echo "| | \`master\` | this PR |"
    echo "|---|---|---|"
    echo "| \`LATEST_VERSION\` | \`${cur_latest}\` | \`${new_latest}\` |"
    echo "| \`LTS_VERSIONS\` | \`${cur_lts}\` | \`${new_lts}\` |"
    echo "| Dockerfile \`ARG CH_VERSION\` | \`${cur_docker}\` | \`${new_latest}\` |"
    echo
    if [ "$new_latest" != "$cur_latest" ]; then
      echo "- ClickHouse **${new_latest}** is the newest upstream release (was ${cur_latest})."
    fi
    for v in $added_lts; do
      echo "- ClickHouse **${v}** is a new upstream LTS release."
    done
    echo
    echo "Merging this publishes nothing: a push to \`master\` is a build-only run. Old LTS entries are never removed automatically."
    echo
    echo "### After merging"
    echo
    if [ -n "$release_versions" ]; then
      echo "Publish the new release(s) by tagging \`master\`, one tag at a time, waiting for each Docker run to finish before pushing the next:"
      echo
      echo '```bash'
      echo "git switch master && git pull"
      for v in $release_versions; do
        gets=":${v}"
        year="$(year_tag_for "$v" "$new_lts")"
        [ -n "$year" ] && gets="${gets}, :${year}"
        [ "$v" = "$new_latest" ] && gets="${gets}, latest"
        echo "git tag v${v}.0 && git push origin v${v}.0   # publishes ${gets}"
      done
      echo '```'
      echo
      echo "Then update the README \"Available versions\" table."
    else
      echo "Nothing to tag: every version this introduces already has a \`vYY.M.*\` tag."
    fi
    echo
    echo "### Build check"
    echo
    echo "A pull request opened with \`GITHUB_TOKEN\` doesn't trigger other workflows, so the Docker workflow doesn't run on this PR by itself. The policy workflow instead starts a build-only run of it against \`${branch}\`, which builds ClickHouse ${new_latest} and shows up under this PR's checks. If it is missing, start it by hand:"
    echo
    echo '```bash'
    echo "gh workflow run docker-publish.yml --ref ${branch}"
    echo '```'
  } >"$BODY_FILE"
fi

if [ "$changed" = "true" ]; then
  echo "Proposed: LATEST_VERSION ${cur_latest} -> ${new_latest}; LTS_VERSIONS '${cur_lts}' -> '${new_lts}'; Dockerfile ${cur_docker} -> ${new_latest}" >&2
else
  echo "Up to date: LATEST_VERSION ${cur_latest}; LTS_VERSIONS '${cur_lts}'. Nothing to propose." >&2
fi
echo "changed=${changed}"
echo "latest_version=${new_latest}"
echo "lts_versions=${new_lts}"
echo "release_versions=${release_versions}"
echo "title=${title}"
