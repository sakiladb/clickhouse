#!/usr/bin/env bash
# Decide which ClickHouse release (YY.M) a CI run builds and, on a release,
# which moving tags it gets. Prints GITHUB_OUTPUT lines on stdout:
#
#   version=   the ClickHouse release to build, e.g. 26.8 (also the :YY.M tag)
#   is_latest= true if a release should also be tagged `latest`
#   year_tag=  the year tag a release should also get, e.g. 26; empty for none
#
# Env: IS_RELEASE (the workflow's release predicate: "true" only for a push of
# a v*.*.* tag), REF_TYPE, REF_NAME (github.ref_type / ref_name), INPUT_VERSION
# (workflow_dispatch input, may be empty). A release also needs
# GITHUB_REPOSITORY, DEFAULT_BRANCH and GH_TOKEN (for `gh api`). POLICY_FILE
# overrides the policy file path (tests).
#
# The version:
#   release            -> the tag's YY.M (v26.8.1 -> 26.8); INPUT_VERSION ignored
#   INPUT_VERSION set  -> that version
#   run on a tag ref   -> the tag's YY.M
#   anything else      -> LATEST_VERSION from the checked-out policy file
#
# A build-only run (anything but a release) never gets `latest` or a year tag,
# may build any version, and never calls gh.
#
# A release reads LATEST_VERSION and LTS_VERSIONS from the policy file *on the
# default branch*, fetched with `gh api`, and fails if either can't be read.
# The tagged commit's own copy isn't trusted: it goes stale as soon as the
# default branch moves on, and a stale copy would let an old release take
# `latest` or the year tag back. Then:
#
#   gate       the version must be LATEST_VERSION or in LTS_VERSIONS, else the
#              release fails before anything is built or pushed
#   is_latest  the version equals LATEST_VERSION
#   year_tag   the version is the highest LTS of its year in LTS_VERSIONS
#              (26.8 -> 26; 26.3 gets none once 26.8 is listed). Never set for
#              a release that isn't in LTS_VERSIONS.
#
# Tested by resolve-version_test.sh.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=.github/scripts/policy-lib.sh
. "${here}/policy-lib.sh"

policy_path="${POLICY_FILE:-.github/clickhouse-policy.env}"

is_release=false
if [ "${IS_RELEASE:-}" = "true" ]; then
  is_release=true
fi

if [ "$is_release" != "true" ] && [ -n "${INPUT_VERSION:-}" ]; then
  version="$INPUT_VERSION"
elif [ "${REF_TYPE:-}" = "tag" ]; then
  version="${REF_NAME#v}"  # v25.8.1 -> 25.8.1
  version="${version%.*}"  # 25.8.1  -> 25.8
else
  version="$(policy_value LATEST_VERSION <"$policy_path")" || version=""
  if [ -z "$version" ]; then
    echo "::error::could not read LATEST_VERSION from ${policy_path}" >&2
    exit 1
  fi
fi

# Must be YY.M, digits only (guards against bad input / injection).
if ! valid_version "$version"; then
  echo "::error::invalid ClickHouse version: '${version}' (expected YY.M, e.g. 25.8)" >&2
  exit 1
fi

is_latest=false
year_tag=""
if [ "$is_release" = "true" ]; then
  where="${policy_path} on ${DEFAULT_BRANCH:-the default branch}"
  policy="$(gh api "repos/${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}/contents/${policy_path}?ref=${DEFAULT_BRANCH:?DEFAULT_BRANCH is required}" \
    -H "Accept: application/vnd.github.raw")" || policy=""
  current_latest="$(printf '%s\n' "$policy" | policy_value LATEST_VERSION)"
  current_lts="$(printf '%s\n' "$policy" | policy_value LTS_VERSIONS)"
  if ! valid_version "$current_latest"; then
    echo "::error::could not read LATEST_VERSION from ${where}" >&2
    exit 1
  fi
  if ! valid_version_list "$current_lts"; then
    echo "::error::could not read LTS_VERSIONS from ${where}" >&2
    exit 1
  fi
  echo "Policy per ${DEFAULT_BRANCH}: newest ${current_latest}; LTS ${current_lts}" >&2

  is_lts=false
  if in_list "$version" "$current_lts"; then
    is_lts=true
  fi
  if [ "$version" = "$current_latest" ]; then
    is_latest=true
  fi

  if [ "$is_latest" != "true" ] && [ "$is_lts" != "true" ]; then
    echo "::error::ClickHouse ${version} is not a published release: only the newest (${current_latest}) and the LTS releases (${current_lts}) are, per ${where}. Nothing was pushed." >&2
    exit 1
  fi

  year_tag="$(year_tag_for "$version" "$current_lts")"
fi

echo "Building ClickHouse ${version} (release: ${is_release}, latest: ${is_latest}, year tag: ${year_tag:-none})" >&2
echo "version=${version}"
echo "is_latest=${is_latest}"
echo "year_tag=${year_tag}"
