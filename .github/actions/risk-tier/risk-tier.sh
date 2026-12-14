#!/usr/bin/env bash
# Reads `git diff --numstat` on stdin (added<TAB>deleted<TAB>path) and prints a review risk
# tier on the first line (routine, standard or high), then one line per reason.
#
# Usage: risk-tier.sh [rules-file]
#
# The rules below hold in any repository. A repository adds its own in a rules file, one
# per line, as `<kind> <regex> [reason]`. Blank lines and lines starting with # are skipped.
# The regex is a bash ERE matched against the path and cannot contain a space.
#
#   high <regex> <reason>            the path makes the change high risk
#   high-if-added <regex> <reason>   the same, but only when lines were added to it
#   routine <regex>                  the path does not count as something to review
#   standard <regex>                 the shared high rules skip this path
#   high-lines <number>              reviewable lines above which a change is high
#   split-lines <number>             reviewable lines above which a split is suggested
set -euo pipefail

RULES_FILE=${1:-}
HIGH_LINES=1000
SPLIT_LINES=400

# Money and identity, matched case-insensitively anywhere in a reviewable path, so a new
# namespace is covered without anyone adding it here. The auth alternatives spell out what
# may follow so that Author* does not match.
SENSITIVE='stripe|checkout|subscription|credit|coupon|payment|billing|invoice|jwt|oauth|passport|(^|/)auth(/|\.|[a-np-z]|ori[sz]|entic)'

HIGH_PATTERNS=(
  '^\.github/'
  '(^|/)(phpunit[^/]*\.xml|phpstan\.neon(\.dist)?|\.eslintrc[^/]*|eslint\.config\.[a-z]+|(jest|vitest)\.config\.[a-z]+)$'
  '\.(tf|tfvars)$'
  '(^|/)ansible/'
  '(^|/)migrations/'
)
HIGH_REASONS=(
  'changes CI configuration'
  'changes linting or test configuration'
  'changes Terraform'
  'changes Ansible'
  'adds or changes a migration'
)
# A check that got weaker needs a person whatever else the change does. A baseline that
# only shrinks is the opposite, so only additions count.
ADDED_PATTERNS=('(^|/)phpstan-baseline\.neon$')
ADDED_REASONS=('adds PHPStan baseline entries')
# Tests, docs and files whose line counts say nothing about how much there is to read.
ROUTINE_PATTERNS=(
  '(^|/)(tests?|__tests__|docs)/'
  '\.(test|spec)\.[cm]?[jt]sx?$'
  '\.md$'
  '(^|/)(composer\.lock|package-lock\.json|yarn\.lock|pnpm-lock\.yaml|go\.sum|\.terraform\.lock\.hcl|phpstan-baseline\.neon)$'
)
REPO_HIGH_PATTERNS=()
REPO_HIGH_REASONS=()
STANDARD_PATTERNS=()

fail() {
  echo "risk-tier: $1" >&2
  exit 2
}

check_pattern() {
  local STATUS=0
  # A bad regex makes the match itself exit 2, which is the status wanted here.
  # shellcheck disable=SC2319
  [[ "" =~ $1 ]] || STATUS=$?
  [ "$STATUS" -ne 2 ] || fail "line $2 of $RULES_FILE: invalid regex: $1"
}

check_number() {
  [[ $1 =~ ^[0-9]+$ ]] || fail "line $2 of $RULES_FILE: $3 needs a number"
}

load_rules() {
  local KIND PATTERN REASON NUMBER=0
  while read -r KIND PATTERN REASON || [ -n "$KIND" ]; do
    NUMBER=$((NUMBER + 1))
    [[ -z $KIND || $KIND == \#* ]] && continue
    [ -n "$PATTERN" ] || fail "line $NUMBER of $RULES_FILE: $KIND needs a value"
    case $KIND in
      high-lines) check_number "$PATTERN" "$NUMBER" "$KIND"; HIGH_LINES=$PATTERN; continue ;;
      split-lines) check_number "$PATTERN" "$NUMBER" "$KIND"; SPLIT_LINES=$PATTERN; continue ;;
    esac
    check_pattern "$PATTERN" "$NUMBER"
    case $KIND in
      high | high-if-added)
        [ -n "$REASON" ] || fail "line $NUMBER of $RULES_FILE: $KIND needs a reason"
        if [ "$KIND" = high ]; then
          REPO_HIGH_PATTERNS+=("$PATTERN"); REPO_HIGH_REASONS+=("$REASON")
        else
          ADDED_PATTERNS+=("$PATTERN"); ADDED_REASONS+=("$REASON")
        fi
        ;;
      routine) ROUTINE_PATTERNS+=("$PATTERN") ;;
      standard) STANDARD_PATTERNS+=("$PATTERN") ;;
      *) fail "line $NUMBER of $RULES_FILE: unknown rule kind: $KIND" ;;
    esac
  done <"$RULES_FILE"
}

if [ -n "$RULES_FILE" ]; then
  [ -r "$RULES_FILE" ] || fail "cannot read $RULES_FILE"
  load_rules
fi

REASONS=()
LINES=0
REVIEWABLE_FILES=0
HIGH=false

reason() {
  local MESSAGE=$1 EXISTING
  for EXISTING in ${REASONS[@]+"${REASONS[@]}"}; do
    [ "$EXISTING" = "$MESSAGE" ] && return
  done
  REASONS+=("$MESSAGE")
}

matches_any() {
  local FILE=$1 PATTERN
  shift
  for PATTERN in "$@"; do
    [[ $FILE =~ $PATTERN ]] && return 0
  done
  return 1
}

while IFS=$'\t' read -r ADDED DELETED FILE; do
  [ -z "${FILE:-}" ] && continue
  # Binary files report "-" for both counts.
  [[ $ADDED =~ ^[0-9]+$ ]] || ADDED=0
  [[ $DELETED =~ ^[0-9]+$ ]] || DELETED=0
  LOWER=$(printf '%s' "$FILE" | tr '[:upper:]' '[:lower:]')

  ROUTINE=false
  matches_any "$FILE" "${ROUTINE_PATTERNS[@]}" && ROUTINE=true
  SHARED=true
  matches_any "$FILE" ${STANDARD_PATTERNS[@]+"${STANDARD_PATTERNS[@]}"} && SHARED=false

  if [ "$SHARED" = true ]; then
    for INDEX in "${!HIGH_PATTERNS[@]}"; do
      if [[ $FILE =~ ${HIGH_PATTERNS[$INDEX]} ]]; then
        HIGH=true; reason "${HIGH_REASONS[$INDEX]}"
      fi
    done
    if [[ $ROUTINE == false && $LOWER =~ $SENSITIVE ]]; then
      HIGH=true; reason "touches billing or authentication code"
    fi
  fi
  for INDEX in ${REPO_HIGH_PATTERNS[@]+"${!REPO_HIGH_PATTERNS[@]}"}; do
    if [[ $FILE =~ ${REPO_HIGH_PATTERNS[$INDEX]} ]]; then
      HIGH=true; reason "${REPO_HIGH_REASONS[$INDEX]}"
    fi
  done
  if [ "$ADDED" -gt 0 ]; then
    for INDEX in "${!ADDED_PATTERNS[@]}"; do
      if [[ $FILE =~ ${ADDED_PATTERNS[$INDEX]} ]]; then
        HIGH=true; reason "${ADDED_REASONS[$INDEX]}"
      fi
    done
  fi

  if [ "$ROUTINE" = false ]; then
    LINES=$((LINES + ADDED + DELETED))
    REVIEWABLE_FILES=$((REVIEWABLE_FILES + 1))
  fi
done

if [ "$LINES" -gt "$HIGH_LINES" ]; then
  HIGH=true; reason "$LINES changed lines outside tests and generated files (over $HIGH_LINES)"
fi

if [ "$HIGH" = true ]; then
  TIER=high
elif [ "$REVIEWABLE_FILES" -eq 0 ]; then
  TIER=routine; reason "only tests, docs or generated files"
else
  TIER=standard
  if [ "$LINES" -gt "$SPLIT_LINES" ]; then
    reason "$LINES changed lines outside tests and generated files (over $SPLIT_LINES): consider splitting"
  fi
fi

echo "$TIER"
for MESSAGE in ${REASONS[@]+"${REASONS[@]}"}; do
  echo "- $MESSAGE"
done
