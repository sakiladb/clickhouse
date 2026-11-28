#!/usr/bin/env bash
# Helpers shared by resolve-version.sh and clickhouse-policy.sh. Sourced, not run.

# policy_value NAME: print NAME's value from a policy file on stdin
# (.github/clickhouse-policy.env). Prints nothing if the line is missing or
# isn't exactly NAME="digits, dots and spaces". A repeated line yields a
# multi-line value, which the valid_* checks below reject.
policy_value() {
  sed -n "s/^$1=\"\([0-9. ]*\)\"[[:space:]]*\$/\1/p"
}

# valid_version V: V is YY.M, digits only.
valid_version() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+$ ]]
}

# valid_version_list L: L is one or more YY.M separated by single spaces.
valid_version_list() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+(\ [0-9]+\.[0-9]+)*$ ]]
}

# version_key V: a number that orders YY.M versions (26.10 > 26.8).
version_key() {
  echo $((10#${1%%.*} * 100 + 10#${1#*.}))
}

# in_list V LIST: V is one of the space-separated entries of LIST.
in_list() {
  local v
  for v in $2; do
    [ "$v" = "$1" ] && return 0
  done
  return 1
}

# year_tag_for V LIST: print V's year (26.8 -> 26) if V is the highest entry of
# its year in LIST, else nothing. Nothing if V isn't in LIST at all.
year_tag_for() {
  local v year="${1%%.*}"
  in_list "$1" "$2" || return 0
  for v in $2; do
    if [ "${v%%.*}" = "$year" ] && [ "$(version_key "$v")" -gt "$(version_key "$1")" ]; then
      return 0 # a newer LTS of the same year holds the year tag
    fi
  done
  echo "$year"
}
