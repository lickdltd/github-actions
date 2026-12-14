#!/usr/bin/env bash
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/risk-tier.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
RULES=""
FAILURES=0

report() {
  local NAME=$1 PASSED=$2 WANTED=$3 OUTPUT=$4
  if [ "$PASSED" = true ]; then
    echo "ok: $NAME"
    return
  fi
  echo "FAIL: $NAME (wanted $WANTED)"
  while IFS= read -r LINE; do echo "    $LINE"; done <<<"$OUTPUT"
  FAILURES=$((FAILURES + 1))
}

# expect <name> <tier> <reason substring, or ""> <numstat line>...
# Runs with the rules file named in $RULES, or with none when it is empty.
expect() {
  local NAME=$1 TIER=$2 REASON=$3 OUTPUT PASSED=true
  shift 3
  OUTPUT=$(printf '%b\n' "$@" | "$SCRIPT" ${RULES:+"$RULES"} 2>&1)
  [ "$(head -n1 <<<"$OUTPUT")" = "$TIER" ] || PASSED=false
  [ -z "$REASON" ] || grep -qF -- "$REASON" <<<"$OUTPUT" || PASSED=false
  report "$NAME" "$PASSED" "$TIER / '$REASON'" "$OUTPUT"
}

# expect_rejected <name> <message substring> <rules line>
expect_rejected() {
  local NAME=$1 MESSAGE=$2 OUTPUT STATUS PASSED=true
  printf '%s\n' "$3" >"$WORK/bad.rules"
  OUTPUT=$(printf '1\t1\tsrc/a.php\n' | "$SCRIPT" "$WORK/bad.rules" 2>&1)
  STATUS=$?
  [ "$STATUS" -eq 2 ] || PASSED=false
  grep -qF -- "$MESSAGE" <<<"$OUTPUT" || PASSED=false
  report "$NAME" "$PASSED" "exit 2 / '$MESSAGE'" "exit $STATUS: $OUTPUT"
}

expect "tests only is routine" routine "only tests" \
  "40\t2\ttests/Unit/TagServiceTest.php"
expect "a nested tests directory is routine" routine "" \
  "40\t2\tapi/laravel/tests/Unit/TagServiceTest.php"
expect "a JavaScript spec file is routine" routine "" \
  "40\t2\tsrc/components/Player.spec.tsx"
expect "docs only is routine" routine "" \
  "12\t3\tREADME.md"
expect "a lockfile only is routine" routine "" \
  "900\t700\tpackage-lock.json"
expect "an empty diff is routine" routine ""
expect "a small change is standard" standard "" \
  "20\t5\tsrc/Services/TagService.php" "30\t0\ttests/Unit/TagServiceTest.php"
expect "a large standard change suggests a split" standard "consider splitting" \
  "300\t150\tsrc/Services/TagService.php"
expect "test lines do not count towards size" standard "" \
  "20\t5\tsrc/Services/TagService.php" "2000\t0\ttests/Unit/TagServiceTest.php"
expect "over the line cap is high" high "over 1000" \
  "800\t300\tsrc/Services/TagService.php"
expect "billing code is high" high "billing or authentication" \
  "3\t1\tapp/Services/Stripe/StripeClient.php"
expect "a billing word in the filename is high" high "billing or authentication" \
  "3\t1\tsrc/listeners/createSubscriptionListener.ts"
expect "auth controllers are high" high "billing or authentication" \
  "3\t1\tapp/Http/Controllers/Auth/LoginController.php"
expect "author is not auth" standard "" \
  "3\t1\tapp/Services/AuthorService.php"
expect "a billing word in a test path is not high" routine "" \
  "30\t0\ttests/Unit/Services/Stripe/StripeClientTest.php"
expect "a migration is high" high "migration" \
  "25\t0\tdatabase/migrations/2026_12_01_000000_add_x.php"
expect "terraform is high" high "Terraform" \
  "4\t1\tinfrastructure/terraform/environment/variables.tf"
expect "ansible is high" high "Ansible" \
  "1\t0\tinfrastructure/ansible/vars/prod.yaml"
expect "workflow changes are high" high "CI" \
  "2\t2\t.github/workflows/ci-cd.yaml"
expect "test configuration is high" high "linting or test" \
  "2\t2\tapi/laravel/phpunit.xml"
expect "new baseline entries are high" high "baseline" \
  "6\t0\tapi/laravel/phpstan-baseline.neon" "10\t2\tsrc/Models/Tag.php"
expect "a shrinking baseline is not" standard "" \
  "0\t6\tapi/laravel/phpstan-baseline.neon" "10\t2\tsrc/Models/Tag.php"
expect "a binary file does not break the count" standard "" \
  "-\t-\tpublic/logo.png"

RULES="$WORK/repo.rules"
cat >"$RULES" <<'RULES_FILE'
# A comment, then a blank line.

high ^deploy/secret_keys/ changes the secret key lists
high-if-added ^lint-ignore\.txt$ adds lint exemptions
routine ^generated/
standard ^modules/.*\.tf$
high-lines 50
split-lines 20
RULES_FILE

expect "a repo high rule applies with its reason" high "changes the secret key lists" \
  "1\t0\tdeploy/secret_keys/prod"
expect "a repo high-if-added rule fires on additions" high "adds lint exemptions" \
  "2\t0\tlint-ignore.txt"
expect "a repo high-if-added rule ignores removals" standard "" \
  "0\t2\tlint-ignore.txt"
expect "a repo routine path is routine" routine "" \
  "500\t0\tgenerated/schema.sql"
expect "a repo standard path skips the shared high rules" standard "" \
  "4\t1\tmodules/queue/main.tf"
expect "the shared rules still apply elsewhere" high "Terraform" \
  "4\t1\tenvironment/main.tf"
expect "a repo standard path is still held to the line cap" high "over 50" \
  "40\t20\tmodules/queue/main.tf"
expect "a repo split threshold applies" standard "over 20" \
  "20\t10\tsrc/Services/TagService.php"

expect_rejected "an unknown kind is rejected" "unknown rule kind" "hihg ^src/ typo"
expect_rejected "an invalid regex is rejected" "invalid regex" "high ^src/( broken"
expect_rejected "a high rule with no reason is rejected" "needs a reason" "high ^src/"
expect_rejected "a threshold that is not a number is rejected" "needs a number" "high-lines lots"

if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES failed"
  exit 1
fi
echo "all passed"
