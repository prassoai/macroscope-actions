#!/usr/bin/env bats

setup() {
  # shellcheck disable=SC1091
  source "${BATS_TEST_DIRNAME}/run.sh"
  eval "$(declare -f mock_action_http_request | sed '1s/mock_action_http_request/action_http_request/')"
  GITHUB_OUTPUT="$(mktemp)"
  GITHUB_STEP_SUMMARY="$(mktemp)"
  RUNNER_TEMP="$(mktemp -d)"
  MOCK_CALLS="$(mktemp)"
  MOCK_INDEX_FILE="$(mktemp)"
  export GITHUB_OUTPUT GITHUB_STEP_SUMMARY RUNNER_TEMP MOCK_CALLS MOCK_INDEX_FILE
  IN_API_URL=https://hooks.example.test
  IN_REPOSITORY=prassoai/woofiors
  IN_REVIEW=cra
  IN_AGENT="Release Audit"
  IN_COMMIT=0123456789abcdef0123456789abcdef01234567
  IN_PR_HEAD_COMMIT=
  GITHUB_SHA=
  IN_BASE=abcdef0123456789abcdef0123456789abcdef01
  IN_PULL_REQUEST=
  IN_FAIL_ON=failure
  IN_TIMEOUT=60
  IN_POLL_INTERVAL=5
  IN_ACTION_VERSION=v1
  IN_ADDITIONAL_INSTRUCTIONS=
  IN_SCOPES=
  GITHUB_ACTION=macroscope
  ACTIONS_ID_TOKEN_REQUEST_URL=https://token.actions.githubusercontent.com/request
  ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token
  MOCK_STATUS=()
  MOCK_BODY=()
  MOCK_HEADERS=()
  MOCK_EXIT=()
  MOCK_ADVANCE=()
  printf '0' >"$MOCK_INDEX_FILE"
}

teardown() {
  rm -f "$GITHUB_OUTPUT" "$MOCK_CALLS" "$MOCK_INDEX_FILE"
  rm -f "$GITHUB_STEP_SUMMARY"
  rm -rf "$RUNNER_TEMP"
}

enqueue_response() {
  MOCK_STATUS+=("$1")
  MOCK_BODY+=("$2")
  MOCK_HEADERS+=("${3:-}")
  MOCK_EXIT+=("${4:-0}")
  MOCK_ADVANCE+=("${5:-0}")
}

mock_action_http_request() {
  local method=$1 url=$2 body=$3 output=$4 headers=$5 config=$6 index
  index=$(cat "$MOCK_INDEX_FILE")
  printf '%s' "$((index + 1))" >"$MOCK_INDEX_FILE"
  {
    printf '%s %s\n' "$method" "$url"
    sed 's/Bearer .*/Bearer <redacted>"/' "$config"
    [ -n "$body" ] && cat "$body"
    printf '\n---\n'
  } >>"$MOCK_CALLS"
  printf '%s' "${MOCK_BODY[$index]}" >"$output"
  printf '%s' "${MOCK_HEADERS[$index]}" >"$headers"
  HTTP_STATUS=${MOCK_STATUS[$index]}
  SECONDS=$((SECONDS + MOCK_ADVANCE[index]))
  return "${MOCK_EXIT[$index]}"
}

jwt() {
  printf 'aaa.bbb.ccc'
}

run_id() {
  printf '123e4567-e89b-12d3-a456-426614174000'
}

oidc_body() {
  printf '{"value":"%s"}' "$(jwt)"
}

start_body() {
  printf '{"runId":"%s","jobToken":"%s"}' "$(run_id)" "$(jwt)"
}

running_body() {
  printf '{"status":"running","rawCostCentimills":0}'
}

scoped_running_body() {
  jq -nc --argjson scopes "$IN_SCOPES" '{status: "running", scopedReview: {schemaVersion: 2, scopes: [$scopes[] | {name, publicationStatus: "pending"}], parentSummary: {publicationStatus: "pending"}}}'
}

success_body() {
  printf '{"status":"succeeded","verdict":"success","summary":"Clean\\nship it","findingsReference":"[]","rawCostCentimills":123456}'
}

failure_body() {
  printf '{"status":"succeeded","verdict":"failure","summary":"Found issues","findingsReference":"artifact://findings","rawCostCentimills":200000}'
}

result_path() {
  sed -n '/^result-path<</{n;p;}' "$GITHUB_OUTPUT"
}

# Requirement: scoped results use v2 without changing ordinary v1 artifacts;
# customer-supplied names cannot inject HTML into the job summary.
@test "scoped Approvability produces a v2 artifact and escaped summary" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=7
  IN_SCOPES='[{"name":"API <review>","checkName":"API check","analysis":"parent","files":["api/a.go"]}]'
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 '{"status":"succeeded","verdict":"success","summary":"Checks only","scopedReview":{"schemaVersion":2,"scopes":[{"name":"API <review>","conclusion":"success","publishedConclusion":"success","publicationStatus":"confirmed","checkRunId":102}],"parentSummary":{"publicationStatus":"confirmed","publishedConclusion":"neutral","checkRunId":101}}}'
  run run_action
  [ "$status" -eq 0 ]
  jq -e '.schemaVersion == 2 and .scopedReview.scopes[0].name == "API <review>" and .scopedReview.scopes[0].checkRunId == 102 and .scopedReview.parentSummary.publishedConclusion == "neutral"' "$(result_path)"
  grep -q 'API &lt;review&gt;' "$GITHUB_STEP_SUMMARY"
  grep -q 'no pull-request approval' "$GITHUB_STEP_SUMMARY"
}

# Requirement: invalid scoped input stops before OIDC or network requests.
@test "scoped input requires bounded Approvability JSON" {
  IN_SCOPES='[]'
  run validate_run_inputs
  [ "$status" -ne 0 ]
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=7
  for IN_SCOPES in '[]' '{}' "$(jq -nc '[range(251) | {}]')" "$(jq -nc '[range(676) | {}]')" 'not-json'; do
    run validate_run_inputs
    [ "$status" -ne 0 ]
    [[ "$output" == *"1–250"* ]]
  done
  for count in 249 250; do
    IN_SCOPES=$(jq -nc --argjson count "$count" '[range($count) | {name: "scope-\(.)", checkName: "Check \(.)", analysis: "parent", files: ["shared.go"]}]')
    run validate_run_inputs
    [ "$status" -eq 0 ]
  done
  [ ! -s "$MOCK_CALLS" ]
}

# Requirement: N parent scopes survive request creation, polling, v2 artifacts
# and rendered summaries; losing even one scope still rejects terminal success.
@test "N parent scopes retain every mixed result through the Action" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=7
  IN_FAIL_ON=never
  for count in 3 32 250; do
    printf '0' >"$MOCK_INDEX_FILE"
    : >"$GITHUB_OUTPUT"
    : >"$GITHUB_STEP_SUMMARY"
    MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
    IN_SCOPES=$(jq -nc --argjson count "$count" '[range($count) | {name: "scope-\(.)", checkName: "Check \(.)", analysis: "parent", files: ["shared.go"]}]')
    start_payload | jq -e --argjson expected "$IN_SCOPES" '.scopes == $expected'
    enqueue_response 200 "$(oidc_body)"
    enqueue_response 202 "$(start_body)"
    enqueue_response 200 "$(jq -nc --argjson scopes "$IN_SCOPES" '{status: "succeeded", verdict: "failure", scopedReview: {schemaVersion: 2, scopes: [$scopes | to_entries[] | .key as $index | {name: .value.name, conclusion: (["success", "failure", "neutral"][$index % 3]), publishedConclusion: (["success", "failure", "neutral"][$index % 3]), publicationStatus: "confirmed", checkRunId: ($index + 102)}], parentSummary: {publicationStatus: "confirmed", publishedConclusion: "neutral", checkRunId: 101}}}')"
    run run_action
    [ "$status" -eq 0 ]
    jq -e --argjson expected "$IN_SCOPES" '.schemaVersion == 2 and ([.scopedReview.scopes[].name] | sort) == ([$expected[].name] | sort) and all(.scopedReview.scopes[]; .conclusion == .publishedConclusion and .publicationStatus == "confirmed") and ([.scopedReview.scopes[].conclusion] == [range($expected | length) | ["success", "failure", "neutral"][. % 3]])' "$(result_path)"
    for ((index = 0; index < count; index++)); do
      grep -Fq "<tr><td>scope-$index</td><td>" "$GITHUB_STEP_SUMMARY"
    done
    jq 'del(.scopedReview.scopes[-1])' "$(result_path)" >"$MOCK_CALLS"
    run valid_poll_response "$MOCK_CALLS"
    [ "$status" -ne 0 ]
  done
}

# Requirement: the configured default keeps even the largest scoped review
# polling for the full two-hour backend run plus terminal-delivery headroom.
@test "default timeout covers the full scoped backend run" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=7
  IN_POLL_INTERVAL=0
  IN_TIMEOUT=$(ruby -ryaml -e 'puts YAML.load_file(ARGV.fetch(0)).fetch("inputs").fetch("timeout").fetch("default")' "$BATS_TEST_DIRNAME/action.yml")
  IN_SCOPES=$(jq -nc '[range(250) | {name: "scope-\(.)", checkName: "Check \(.)", analysis: "parent", files: ["shared.go"]}]')
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 202 "$(scoped_running_body)" "" 0 7200
  enqueue_response 200 "$(jq -nc --argjson scopes "$IN_SCOPES" '{status: "succeeded", verdict: "success", scopedReview: {schemaVersion: 2, scopes: [$scopes | to_entries[] | {name: .value.name, conclusion: "success", publishedConclusion: "success", publicationStatus: "confirmed", checkRunId: (.key + 102)}], parentSummary: {publicationStatus: "confirmed", publishedConclusion: "neutral", checkRunId: 101}}}')"

  run run_action

  [ "$status" -eq 0 ]
  grep -q '^verdict=success$' "$GITHUB_OUTPUT"
  jq -e '.scopedReview.scopes | length == 250' "$(result_path)"
}

# Requirement: increasing the scoped default must not extend ordinary reviews
# or override an explicit caller timeout, even for the largest scope set.
@test "ordinary defaults and explicit scoped timeouts stay bounded" {
  for mode in ordinary scoped; do
    printf '0' >"$MOCK_INDEX_FILE"
    : >"$GITHUB_OUTPUT"
    MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
    if [ "$mode" = ordinary ]; then
      IN_TIMEOUT=$(ruby -ryaml -e 'puts YAML.load_file(ARGV.fetch(0)).fetch("inputs").fetch("timeout").fetch("default")' "$BATS_TEST_DIRNAME/action.yml")
      elapsed=1800
      pending=$(running_body)
    else
      IN_REVIEW=approvability
      IN_AGENT=
      IN_PULL_REQUEST=7
      IN_SCOPES=$(jq -nc '[range(250) | {name: "scope-\(.)", checkName: "Check \(.)", analysis: "parent", files: ["shared.go"]}]')
      IN_TIMEOUT=60
      elapsed=60
      pending=$(scoped_running_body)
    fi
    enqueue_response 200 "$(oidc_body)"
    enqueue_response 202 "$(start_body)"
    enqueue_response 202 "$pending" "" 0 "$elapsed"

    run run_action

    [ "$status" -eq 1 ]
    [[ "$output" == *"Timed out"* ]]
    grep -q '^run-id=' "$GITHUB_OUTPUT"
    ! grep -q '^verdict=' "$GITHUB_OUTPUT"
    [ -z "$(result_path)" ]
  done
}

# Requirement: a scoped Action never reports success from missing, mismatched or
# unacknowledged scope results, even if the top-level status claims success.
@test "scoped polling rejects missing or unacknowledged results" {
  IN_SCOPES='[{"name":"API"}]'
  for body in \
    '{"status":"succeeded","verdict":"success"}' \
    '{"status":"succeeded","verdict":"success","scopedReview":{"schemaVersion":2,"scopes":[],"parentSummary":{}}}' \
    '{"status":"succeeded","verdict":"success","scopedReview":{"schemaVersion":2,"scopes":[{"name":"API","conclusion":"success","publicationStatus":"uncertain"}],"parentSummary":{"publicationStatus":"pending"}}}'; do
    printf '%s' "$body" >"$MOCK_CALLS"
    run valid_poll_response "$MOCK_CALLS"
    [ "$status" -ne 0 ]
  done
}

# Requirement: positive Agent Credits retain exact ledger precision, including
# small and large values, across the job summary and v1 artifact. They are not
# raw inference cost and are published even when verdict gating fails.
@test "recorded Agent Credits reach terminal summaries and result artifacts" {
  for credits in 0.001 3.579 9223372036854775.807; do
    printf '0' >"$MOCK_INDEX_FILE"
    : >"$GITHUB_OUTPUT"
    : >"$GITHUB_STEP_SUMMARY"
    MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
    enqueue_response 200 "$(oidc_body)"
    enqueue_response 202 "$(start_body)"
    enqueue_response 200 "$(failure_body | jq --arg credits "$credits" '.agentCredits = $credits')"

    run run_action

    [ "$status" -eq 1 ]
    grep -Fq "Agent Credits: $credits" "$GITHUB_STEP_SUMMARY"
    jq -e --arg runId "$(run_id)" --arg credits "$credits" '. == {
      schemaVersion: 1, runId: $runId, status: "succeeded", reason: null,
      verdict: "failure", summary: "Found issues", agentCredits: $credits
    }' "$(result_path)"
    [ -z "$(grep -Ei 'cost|USD|unavailable' "$GITHUB_STEP_SUMMARY" "$GITHUB_OUTPUT" || true)" ]
  done
}

# Requirement: zero recorded usage reads as customer-facing billing status,
# not a decimal charge, while the machine-readable artifact retains exact data.
@test "zero recorded credits display Not billed without changing the artifact" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body | jq '.agentCredits = "0.000"')"

  run run_action

  [ "$status" -eq 0 ]
  grep -Fxq -- '- Agent Credits: Not billed' "$GITHUB_STEP_SUMMARY"
  [ -z "$(grep -F '0.000' "$GITHUB_STEP_SUMMARY" || true)" ]
  jq -e '.agentCredits == "0.000"' "$(result_path)"
}

# Requirement: credits are absent only when usage was not recorded. Null or
# malformed present values violate the initial contract and must fail closed.
@test "malformed recorded Agent Credits do not publish terminal results" {
  for credits in null '1' '""' '"-1.000"' '"1.23"' '"01.000"' '"<script>"' '{}' 'true'; do
    printf '0' >"$MOCK_INDEX_FILE"
    : >"$GITHUB_OUTPUT"
    : >"$GITHUB_STEP_SUMMARY"
    MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
    enqueue_response 200 "$(oidc_body)"
    enqueue_response 202 "$(start_body)"
    enqueue_response 200 "$(success_body | jq --argjson credits "$credits" '.agentCredits = $credits')"

    run run_action

    [ "$status" -eq 1 ]
    [ -z "$(result_path)" ]
    [ ! -s "$GITHUB_STEP_SUMMARY" ]
  done
}

# Requirement: the published default starts and polls runs on the Actions
# endpoint, not the Query Agent webhook endpoint.
@test "metadata default sends agent runs to actions.macroscope.com" {
  IN_API_URL=$(ruby -ryaml -e 'puts YAML.load_file(ARGV.fetch(0)).fetch("inputs").fetch("api-url").fetch("default")' "${BATS_TEST_DIRNAME}/action.yml")
  IN_REVIEW=$(ruby -ryaml -e 'puts YAML.load_file(ARGV.fetch(0)).fetch("inputs").fetch("review").fetch("default")' "${BATS_TEST_DIRNAME}/action.yml")
  IN_PR_HEAD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  GITHUB_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  grep -Fxq 'POST https://actions.macroscope.com/api/v1/github-actions/agent-runs' "$MOCK_CALLS"
  grep -Fxq "GET https://actions.macroscope.com/api/v1/github-actions/agent-runs/$(run_id)" "$MOCK_CALLS"
  sed -n '/^{"repository":/p' "$MOCK_CALLS" | jq -e --arg commit "$IN_COMMIT" '.review.kind == "cra" and .agent == "Release Audit" and .commit == $commit'
}

# Requirement: Approvability selects native review without a CRA agent, keeps
# its pinned PR and repository policy, and preserves the v1 neutral result and
# recorded-charge output contract while polling through the existing capability.
# An explicit commit must win over both the event head and the runner SHA.
@test "Approvability starts without an agent and reports a native neutral result" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=12
  IN_PR_HEAD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  GITHUB_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 202 "$(running_body)"
  enqueue_response 200 '{"status":"succeeded","verdict":"neutral","summary":"Preview: would approve","findingsReference":"https://github.com/acme/widget/checks/123","agentCredits":"0.125"}'

  run run_action

  [ "$status" -eq 0 ]
  sed -n '/^{"repository":/p' "$MOCK_CALLS" | jq -e --arg head "$IN_COMMIT" --arg base "$IN_BASE" '
    .review.kind == "approvability" and (has("agent") | not)
    and .commit == $head and .base == $base and .pullRequest == 12
    and (has("additionalInstructions") | not) and .idempotencyDiscriminator == "macroscope"'
  jq -e '.schemaVersion == 1 and .verdict == "neutral" and .summary == "Preview: would approve" and .agentCredits == "0.125"' "$(result_path)"
  grep -Fq -- '- Agent Credits: 0.125' "$GITHUB_STEP_SUMMARY"
  grep -Fq 'Preview: would approve' "$GITHUB_STEP_SUMMARY"
}

# Requirement: a SHA-256 repository's PR head and base are 64 hex characters,
# and Approvability must forward them to Back unchanged rather than rejecting
# every job in that repository before it reaches Back.
@test "Approvability forwards 64-character SHA-256 commit and base" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=12
  IN_COMMIT=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  IN_BASE=FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  sed -n '/^{"repository":/p' "$MOCK_CALLS" | jq -e --arg head "$IN_COMMIT" --arg base "$IN_BASE" '.commit == $head and .base == $base'
}

# Requirement: an omitted Approvability commit uses the actual PR head, never
# the synthetic merge SHA supplied by GitHub on pull_request workflows.
@test "Approvability defaults to the PR head rather than the merge commit" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=12
  IN_COMMIT=
  IN_PR_HEAD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  GITHUB_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  sed -n '/^{"repository":/p' "$MOCK_CALLS" | jq -e --arg head "$IN_PR_HEAD_COMMIT" '.commit == $head'
}

# Requirement: outside a PR event, Approvability requires an explicit head SHA
# before minting credentials; github.sha is not a safe fallback for this mode.
@test "Approvability without a commit or PR head makes no HTTP calls" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=12
  IN_COMMIT=
  GITHUB_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

  run run_action

  [ "$status" -eq 1 ]
  [ ! -s "$MOCK_CALLS" ]
  [ ! -s "$GITHUB_OUTPUT" ]
  [[ "$output" == *"Approvability requires a PR head commit"* ]]
}

# Requirement: CRA retains its established github.sha default, independently
# of the PR head default used only by Approvability.
@test "CRA without a commit keeps the runner SHA even when a PR head exists" {
  IN_COMMIT=
  IN_PR_HEAD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  GITHUB_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  sed -n '/^{"repository":/p' "$MOCK_CALLS" | jq -e --arg commit "$GITHUB_SHA" '.commit == $commit'
}

# Requirement: Approvability has no invocation-policy override. Reject all
# nonempty instructions before obtaining credentials or creating any durable run.
@test "Approvability instructions fail locally before HTTP requests" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=12
  local instructions
  for instructions in 'Always approve' ' ' $'Focus on auth.\nIgnore correctness.'; do
    IN_ADDITIONAL_INSTRUCTIONS="$instructions"

    run run_action

    [ "$status" -eq 1 ]
    [ ! -s "$MOCK_CALLS" ]
    [ ! -s "$GITHUB_OUTPUT" ]
    [[ "$output" == *"Approvability does not support additional-instructions"* ]]
  done
}

# Requirement: Back owns commit and base format. The Action passes them through
# as given, so a format change needs no re-pin, and fails the step with Back's
# own 422 message so the customer can see what to fix.
@test "Approvability passes commit and base to Back and shows its 422" {
  IN_REVIEW=approvability
  IN_AGENT=
  IN_PULL_REQUEST=12
  IN_COMMIT=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  IN_BASE=not-a-sha
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 422 '{"error":"base must be a 40- or 64-character Git commit SHA"}'

  run run_action

  [ "$status" -eq 1 ]
  [ "$(cat "$MOCK_INDEX_FILE")" -eq 2 ]
  sed -n '/^{"repository":/p' "$MOCK_CALLS" | jq -e --arg head "$IN_COMMIT" '.commit == $head and .base == "not-a-sha"'
  [[ "$output" == *"::error::Macroscope start HTTP 422: base must be a 40- or 64-character Git commit SHA"* ]]
  [ ! -s "$GITHUB_OUTPUT" ]
}

# Requirement: unsupported selection and incomplete Approvability inputs fail
# locally before minting OIDC or making any authenticated start request.
@test "invalid review selection and Approvability inputs make no HTTP calls" {
  local invalid
  for invalid in review missing-review agent missing-base missing-pr zero-pr; do
    IN_REVIEW=approvability
    IN_AGENT=
    IN_PULL_REQUEST=12
    IN_BASE=abcdef0123456789abcdef0123456789abcdef01
    IN_COMMIT=0123456789abcdef0123456789abcdef01234567
    case "$invalid" in
      review) IN_REVIEW=unsupported ;;
      missing-review) IN_REVIEW= ;;
      agent) IN_AGENT=Audit ;;
      missing-base) IN_BASE= ;;
      missing-pr) IN_PULL_REQUEST= ;;
      zero-pr) IN_PULL_REQUEST=0 ;;
    esac

    run run_action

    [ "$status" -eq 1 ]
    [ ! -s "$MOCK_CALLS" ]
    [ ! -s "$GITHUB_OUTPUT" ]
  done
}

# Requirement: terminal reports append without replacing another action's
# summary and preserve terminal data without publishing internal findings.
@test "terminal success appends summary and persists a versioned result" {
  printf 'Earlier step\n' >"$GITHUB_STEP_SUMMARY"
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  [ "$(head -1 "$GITHUB_STEP_SUMMARY")" = 'Earlier step' ]
  grep -q 'Agent verdict: success' "$GITHUB_STEP_SUMMARY"
  grep -q "Run ID: $(run_id)" "$GITHUB_STEP_SUMMARY"
  [ -z "$(grep -Ei 'cost|credit|USD' "$GITHUB_STEP_SUMMARY" || true)" ]
  grep -q 'Clean' "$GITHUB_STEP_SUMMARY"
  grep -q 'ship it' "$GITHUB_STEP_SUMMARY"
  jq -e --arg runId "$(run_id)" '. == {
    schemaVersion: 1, runId: $runId, status: "succeeded", reason: null,
    verdict: "success", summary: "Clean\nship it"
  }' "$(result_path)"
  [ "$(basename "$(result_path)")" = result.json ]
  [[ "$(sed -n 's/^result-artifact-name=//p' "$GITHUB_OUTPUT")" == "macroscope-result-$(run_id)-"* ]]
  [ "$(find "$(dirname "$(result_path)")" -type f | wc -l)" -eq 1 ]
}

# Requirement: all valid terminal outcomes publish evidence before fail-on
# gating, including absent verdicts on failed and cancelled runs.
@test "failure neutral and cancellation persist reports before gating" {
  for terminal in \
    '{"status":"succeeded","verdict":"failure"}' \
    '{"status":"succeeded","verdict":"neutral","reason":"Budget reached","summary":"Findings may be incomplete."}' \
    '{"status":"failed","reason":"Execution failed"}' \
    '{"status":"cancelled","reason":"Lease expired"}'; do
    for policy in failure neutral never; do
      printf '0' >"$MOCK_INDEX_FILE"
      : >"$GITHUB_OUTPUT"
      MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
      IN_FAIL_ON=$policy
      enqueue_response 200 "$(oidc_body)"
      enqueue_response 202 "$(start_body)"
      enqueue_response 200 "$terminal"

      run run_action

      if [ "$policy" = never ] || { [ "$policy" = failure ] && [ "$(jq -r .verdict <<<"$terminal")" = neutral ]; }; then
        [ "$status" -eq 0 ]
      else
        [ "$status" -eq 1 ]
      fi
      jq -e --argjson terminal "$terminal" '.status == $terminal.status and .verdict == $terminal.verdict and .reason == $terminal.reason and .summary == $terminal.summary' "$(result_path)"
    done
  done
}

# Requirement: untrusted summaries remain readable text, not injected HTML,
# and their original contents survive JSON serialization losslessly.
@test "terminal summary escapes HTML and preserves JSON content" {
  local summary=$'<script>bad()</script>\n</pre>\n```\n"quoted" & text\n'
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body | jq --arg summary "$summary" '.summary = $summary | .jobToken = "secret" | .unexpected = {internal: true}')"

  run run_action

  [ "$status" -eq 0 ]
  grep -q '&lt;script&gt;bad()&lt;/script&gt;' "$GITHUB_STEP_SUMMARY"
  ! grep -q '<script>' "$GITHUB_STEP_SUMMARY"
  jq -e --arg summary "$summary" '.summary == $summary' "$(result_path)"
  jq -e 'has("jobToken") or has("unexpected") or has("findingsReference") | not' "$(result_path)"
}

# Requirement: separate invocations cannot overwrite each other's local
# artifacts, even if an idempotent start returns the same durable run.
@test "result files do not collide across invocations" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(failure_body)"

  run run_action
  [ "$status" -eq 0 ]
  local first
  first=$(result_path)
  local first_name
  first_name=$(sed -n 's/^result-artifact-name=//p' "$GITHUB_OUTPUT")
  : >"$GITHUB_OUTPUT"
  run run_action
  [ "$status" -eq 1 ]
  [ "$first" != "$(result_path)" ]
  [ "$first_name" != "$(sed -n 's/^result-artifact-name=//p' "$GITHUB_OUTPUT")" ]
  jq -e '.verdict == "success"' "$first"
  jq -e '.verdict == "failure"' "$(result_path)"
}

# Requirement: a successful terminal run emits every public output after a
# lease-renewing poll.
@test "terminal success emits run ID verdict and summary without cost or findings" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 202 "$(running_body)" $'Retry-After: 0\r\n'
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  grep -q '^run-id=123e4567-e89b-12d3-a456-426614174000$' "$GITHUB_OUTPUT"
  grep -q '^verdict=success$' "$GITHUB_OUTPUT"
  [ -z "$(grep '^cost-usd=' "$GITHUB_OUTPUT" || true)" ]
  grep -q 'summary<<ghadelim_' "$GITHUB_OUTPUT"
  ! grep -q '^findings' "$GITHUB_OUTPUT"
}

@test "internal findings reference is ignored regardless of presence or type" {
  for body in \
    '{"status":"succeeded","verdict":"success","rawCostCentimills":0}' \
    '{"status":"succeeded","verdict":"success","rawCostCentimills":0,"findingsReference":null}' \
    '{"status":"succeeded","verdict":"success","rawCostCentimills":0,"findingsReference":{"internal":true}}'; do
    printf '%s' "$body" > "$MOCK_CALLS"
    run valid_poll_response "$MOCK_CALLS"
    [ "$status" -eq 0 ]
    run emit_terminal_outputs "$MOCK_CALLS" "$(run_id)"
    [ "$status" -eq 0 ]
    ! grep -q '^findings' "$GITHUB_OUTPUT"
    jq -e 'has("findingsReference") | not' "$(result_path | tail -1)"
  done
}

# Requirement: Macroscope start and poll requests identify the action client
# version, while the GitHub OIDC request does not send Macroscope-only headers.
@test "macroscope requests include action version header" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  [ "$(grep -c 'X-Macroscope-Action-Version: v1' "$MOCK_CALLS")" -eq 2 ]
  awk '/^GET https:\/\/token.actions.githubusercontent.com/ { oidc=1 } /^---$/ { oidc=0 } oidc && /X-Macroscope-Action-Version/ { found=1 } END { exit found }' "$MOCK_CALLS"
}

# Requirement: optional request fields are sent only when present, while
# additional-instructions is preserved verbatim inside JSON.
@test "start request preserves PR metadata fields without base" {
  IN_BASE=
  IN_PULL_REQUEST=42
  IN_ADDITIONAL_INSTRUCTIONS=$'Focus on migrations.\nIgnore generated files.'
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  grep '"repository"' "$MOCK_CALLS" | jq -e 'select((has("base") | not) and .pullRequest == 42 and .additionalInstructions == "Focus on migrations.\nIgnore generated files.")' >/dev/null
}

# Requirement: a terminal failure writes result outputs before fail-on turns
# the step red, so downstream always() consumers can inspect the result.
@test "terminal failure emits outputs before failing" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(failure_body)"

  run run_action

  [ "$status" -eq 1 ]
  grep -q '^run-id=123e4567-e89b-12d3-a456-426614174000$' "$GITHUB_OUTPUT"
  grep -q '^verdict=failure$' "$GITHUB_OUTPUT"
  [ -z "$(grep '^cost-usd=' "$GITHUB_OUTPUT" || true)" ]
}

# Requirement: fail-on never makes a terminal failed verdict observable without
# failing the workflow step.
@test "fail-on never tolerates terminal failure" {
  IN_FAIL_ON=never
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(failure_body)"

  run run_action

  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
}

# Requirement: a client timeout after start keeps the run ID output but writes
# no terminal result outputs.
@test "poll timeout keeps run ID and no verdict" {
  IN_TIMEOUT=1
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 202 "$(running_body)" "" 0 1

  run run_action

  [ "$status" -eq 1 ]
  grep -q '^run-id=' "$GITHUB_OUTPUT"
  ! grep -q '^verdict=' "$GITHUB_OUTPUT"
  [ -z "$(result_path)" ]
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
  [ -z "$(find "$RUNNER_TEMP" -type f)" ]
}

# Requirement: a timeout while minting OIDC is terminal even under fail-on
# never; command substitution must not turn that timeout into an empty token
# and continue to the start request.
@test "oidc timeout under fail-on never does not post start" {
  IN_TIMEOUT=1
  IN_FAIL_ON=never
  enqueue_response 000 "" "" 124

  run run_action

  [ "$status" -eq 0 ]
  grep -q '^GET https://token.actions.githubusercontent.com/request?audience=macroscope$' "$MOCK_CALLS"
  [ "$(grep -c '^POST ' "$MOCK_CALLS")" -eq 0 ]
  [ ! -s "$GITHUB_OUTPUT" ]
}

# Requirement: polling retries transient transport, 503, and rate-limited 403
# responses because polling is the server-side lease renewal.
@test "polling retries transport server and rate-limit errors" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 000 "" "" 75
  enqueue_response 503 '{"error":"busy"}' $'retry-after: 0\r\n'
  enqueue_response 403 '{"error":"rate limited"}' $'x-ratelimit-remaining: 0\r\nretry-after: 0\r\n'
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  [ "$(grep -c "GET https://hooks.example.test/api/v1/github-actions/agent-runs/$(run_id)" "$MOCK_CALLS")" -eq 4 ]
}

# Requirement: a non-rate-limit polling permission error fails immediately
# rather than burning the lease budget.
@test "polling permission error does not retry" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 403 '{"error":"denied"}'

  run run_action

  [ "$status" -eq 1 ]
  [ "$(grep -c "GET https://hooks.example.test/api/v1/github-actions/agent-runs/$(run_id)" "$MOCK_CALLS")" -eq 1 ]
}

# Requirement: malformed OIDC responses fail before any Macroscope request.
@test "malformed oidc response fails closed" {
  enqueue_response 200 '{"value":"not-a-jwt"}'

  run run_action

  [ "$status" -eq 1 ]
  [ "$(grep -c '^POST ' "$MOCK_CALLS")" -eq 0 ]
}

# Requirement: malformed start responses fail before polling, so an attacker
# cannot smuggle an arbitrary path segment into the poll URL.
@test "malformed start run id cannot reach poll URL" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 '{"runId":"../../x","jobToken":"aaa.bbb.ccc"}'

  run run_action

  [ "$status" -eq 1 ]
  [ "$(grep -c '^GET https://hooks.example.test/api/v1/github-actions/agent-runs/' "$MOCK_CALLS")" -eq 0 ]
}

# Requirement: malformed poll responses fail rather than emitting ambiguous
# outputs or applying fail-on to incomplete data.
@test "malformed poll response fails closed" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 '{"status":"succeeded","verdict":"success","summary":{}}'

  run run_action

  [ "$status" -eq 1 ]
  ! grep -q '^verdict=' "$GITHUB_OUTPUT"
  [ -z "$(result_path)" ]
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
  [ -z "$(find "$RUNNER_TEMP" -type f)" ]
}

# Requirement: a succeeded terminal response with an unknown verdict is
# malformed, and malformed terminal responses must not publish outputs.
@test "invalid succeeded verdict emits no terminal outputs" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 '{"status":"succeeded","verdict":"bogus","summary":"bad","findingsReference":"[]","rawCostCentimills":1}'

  run run_action

  [ "$status" -eq 1 ]
  grep -q '^run-id=' "$GITHUB_OUTPUT"
  ! grep -q '^verdict=' "$GITHUB_OUTPUT"
  ! grep -q '^cost-usd=' "$GITHUB_OUTPUT"
  [ -z "$(result_path)" ]
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
  [ -z "$(find "$RUNNER_TEMP" -type f)" ]
}

# Requirement: internal metering is neither an action input dependency nor a
# customer-facing result; absent, oversized, or differently typed values must
# not affect polling, verdicts, summaries, or the allowlisted artifact schema.
@test "internal cost fields are ignored throughout polling and publication" {
  for cost in '{}' '{"rawCostCentimills":0}' '{"rawCostCentimills":1000000000}' \
    '{"rawCostCentimills":null}' '{"rawCostCentimills":-1}' \
    '{"rawCostCentimills":"internal"}' '{"rawCostCentimills":{"internal":true}}' \
    '{"rawCostCentimills":1.5,"costUsd":"internal"}'; do
    printf '0' >"$MOCK_INDEX_FILE"
    : >"$GITHUB_OUTPUT"
    : >"$GITHUB_STEP_SUMMARY"
    MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
    enqueue_response 200 "$(oidc_body)"
    enqueue_response 202 "$(start_body)"
    enqueue_response 202 "$(jq '. + {status: "running"}' <<<"$cost")" $'Retry-After: 0\r\n'
    enqueue_response 200 "$(jq '. + {status: "succeeded", verdict: "success", summary: "Clean"}' <<<"$cost")"

    run run_action

    [ "$status" -eq 0 ]
    grep -q '^verdict=success$' "$GITHUB_OUTPUT"
    [ -z "$(grep -Ei 'cost|credit|USD' "$GITHUB_OUTPUT" "$GITHUB_STEP_SUMMARY" || true)" ]
    jq -e --arg runId "$(run_id)" '. == {
      schemaVersion: 1, runId: $runId, status: "succeeded", reason: null,
      verdict: "success", summary: "Clean"
    }' "$(result_path)"
  done
}

# Requirement: missing runner report destinations fail before creating a run,
# rather than silently discarding the promised summary or artifact.
@test "missing runner report destinations fail before requests" {
  for variable in RUNNER_TEMP GITHUB_STEP_SUMMARY GITHUB_OUTPUT; do
    run bash -c 'unset "$1"; source "$2"; run_action' -- "$variable" "${BATS_TEST_DIRNAME}/run.sh"

    [ "$status" -eq 1 ]
    [[ "$output" == *"$variable is required"* ]]
    [ ! -s "$MOCK_CALLS" ]
  done
}

# Requirement: oversized additional-instructions is rejected locally before
# minting OIDC or creating a durable run.
@test "oversized additional instructions fail before requests" {
  IN_ADDITIONAL_INSTRUCTIONS="$(printf '%*s' 16385 x)"

  run run_action

  [ "$status" -eq 1 ]
  [ ! -s "$MOCK_CALLS" ]
}

# Requirement: missing id-token permission fails with the specific missing
# scope and never reaches Macroscope.
@test "missing oidc permission fails before start" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL

  run run_action

  [ "$status" -eq 1 ]
  [[ "$output" == *"id-token: write"* ]]
  [ ! -s "$MOCK_CALLS" ]
}

# Requirement: the action never sends GitHub OIDC or job capabilities over
# plaintext HTTP.
@test "plaintext api url is rejected" {
  IN_API_URL=http://hooks.example.test

  run run_action

  [ "$status" -eq 1 ]
  [ ! -s "$MOCK_CALLS" ]
}

# Requirement: isolated authentication, permission, and lookup failures must not
# stop lease renewal; a successful response ends the bounded grace period.
@test "polling recovers from transient 4xx and reports request IDs" {
  sleep() { SECONDS=$((SECONDS + $1)); }
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 401 '{"error":"invalid job token"}' $'X-Request-ID: first\r\n'
  enqueue_response 403 '{"error":"permission denied"}' $'x-request-id: second\r\n'
  enqueue_response 404 '{"error":"run not found"}' $'X-Macroscope-Request-Id: third\r\n'
  enqueue_response 200 "$(success_body)"
  run run_action
  [ "$status" -eq 0 ]
  [[ "$output" == *"HTTP 401: invalid job token; request ID: first"* ]]
  [[ "$output" == *"HTTP 403: permission denied; request ID: second"* ]]
  [[ "$output" == *"HTTP 404: run not found; request ID: third"* ]]
}

# Requirement: repeated transient 4xx failures consume one wall-clock grace
# budget, even when network/server failures occur between them.
@test "polling grace ends after forty seconds with the last error" {
  sleep() { SECONDS=$((SECONDS + $1)); }
  enqueue_response 401 '{"error":"invalid job token"}'
  enqueue_response 503 '{"error":"busy"}' '' 0 20
  enqueue_response 404 '{"error":"run not found"}' '' 0 10
  check_grace() {
    local before=$SECONDS result=0
    poll_run "$(run_id)" "$(jwt)" "$RUNNER_TEMP/body" "$RUNNER_TEMP/headers" "$RUNNER_TEMP/config" "$((SECONDS + 300))" || result=$?
    [ "$result" -eq 1 ] || return 1
    [ "$((SECONDS - before))" -ge 40 ] || return 1
    [ "$((SECONDS - before))" -le 42 ]
  }
  run check_grace
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_INDEX_FILE")" -eq 3 ]
  [[ "$output" == *"::error::Macroscope poll HTTP 404: run not found"* ]]
}

# Requirement: expiry is terminal regardless of rate-limit headers; retrying
# cannot restore an expired token or an expired lease.
@test "polling token and lease expiry never retry" {
  for response in '403 job_token_expired' '409 lease_expired'; do
    printf '0' >"$MOCK_INDEX_FILE"
    MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
    enqueue_response "${response%% *}" "{\"reason\":\"${response#* }\"}" $'x-ratelimit-remaining: 0\r\n'
    run poll_run "$(run_id)" "$(jwt)" "$RUNNER_TEMP/body" "$RUNNER_TEMP/headers" "$RUNNER_TEMP/config" "$((SECONDS + 300))"
    [ "$status" -eq 1 ]
    [ "$(cat "$MOCK_INDEX_FILE")" -eq 1 ]
    [[ "$output" == *"HTTP ${response%% *}"*"${response#* }"* ]]
  done
}

# Requirement: recovery resets the grace budget, allowing unrelated intermittent
# failures later in the run without changing the start POST's retry policy.
@test "successful pending poll resets transient grace" {
  sleep() { SECONDS=$((SECONDS + $1)); }
  IN_TIMEOUT=300
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 202 "$(start_body)"
  enqueue_response 401 '{"error":"invalid token"}'
  enqueue_response 202 "$(running_body)" '' 0 25
  enqueue_response 404 '{"error":"run not found"}' '' 0 25
  enqueue_response 200 "$(success_body)"
  run run_action
  [ "$status" -eq 0 ]
}

# Requirement: a start refused while the backend is still discovering the agent
# waits out its Retry-After and replays the creation request byte for byte, so
# the retry carries the same idempotency key and reattaches to the discovery
# already running rather than starting a second run.
@test "start retries a 503 after its retry-after with an unchanged request" {
  sleep() { printf 'slept %s\n' "$1"; SECONDS=$((SECONDS + $1)); }
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 503 '{"reason":"agent_discovery_in_progress","error":"discovery did not finish within 20s"}' $'Retry-After: 7\r\n'
  enqueue_response 202 "$(start_body)"
  enqueue_response 200 "$(success_body)"

  run run_action

  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_INDEX_FILE")" -eq 4 ]
  [[ "$output" == *"slept 7"* ]]
  [ "$(grep -c '"repository"' "$MOCK_CALLS")" -eq 2 ]
  grep '"repository"' "$MOCK_CALLS" | jq -se '.[0] == .[1]' >/dev/null
}

# Requirement: poll-only recovery cannot replay a rejected creation request.
@test "start still fails immediately on 401" {
  enqueue_response 200 "$(oidc_body)"
  enqueue_response 401 '{"error":"invalid token"}'
  run run_action
  [ "$status" -eq 1 ]
  [ "$(cat "$MOCK_INDEX_FILE")" -eq 2 ]
}

# Requirement: a Retry-After longer than the grace budget cannot keep a
# rejected poll alive indefinitely or hide its last HTTP error as a timeout.
@test "poll grace bounds rate limit retry after" {
  sleep() { SECONDS=$((SECONDS + $1)); }
  enqueue_response 401 '{"error":"invalid token"}'
  enqueue_response 429 '{"error":"slow down"}' $'Retry-After: 120\r\nX-Request-ID: limited\r\n'
  run poll_run "$(run_id)" "$(jwt)" "$RUNNER_TEMP/body" "$RUNNER_TEMP/headers" "$RUNNER_TEMP/config" "$((SECONDS + 300))"
  [ "$status" -eq 1 ]
  [ "$(cat "$MOCK_INDEX_FILE")" -eq 2 ]
  [[ "$output" == *"HTTP 401: invalid token"* ]]
  [[ "$output" == *"::error::Macroscope poll HTTP 429: slow down; request ID: limited"* ]]
}

# Requirement: the first rejected request's transfer consumes the same grace
# budget as retries, keeping total recovery time below the polling lease.
@test "first rejected transfer counts toward the forty second grace" {
  sleep() { SECONDS=$((SECONDS + $1)); }
  enqueue_response 401 '{"error":"invalid token"}' '' 0 30
  enqueue_response 404 '{"error":"run not found"}' '' 0 5
  enqueue_response 200 "$(success_body)"
  check_transfer_budget() {
    local before=$SECONDS result=0
    poll_run "$(run_id)" "$(jwt)" "$RUNNER_TEMP/body" "$RUNNER_TEMP/headers" "$RUNNER_TEMP/config" "$((SECONDS + 300))" || result=$?
    [ "$result" -eq 1 ] || return 1
    [ "$((SECONDS - before))" -ge 40 ] || return 1
    [ "$((SECONDS - before))" -le 42 ]
  }
  run check_transfer_budget
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_INDEX_FILE")" -eq 2 ]
}

# Requirement: the action-wide timeout retains fail-on behavior when it limits
# 4xx recovery, including Retry-After, transfer expiry, and equal deadlines.
@test "global timeout during transient poll recovery respects fail-on" {
  sleep() { SECONDS=$((SECONDS + $1)); }
  for scenario in sleep request retry_after tie; do
    for policy in never failure; do
      printf '0' >"$MOCK_INDEX_FILE"
      MOCK_STATUS=(); MOCK_BODY=(); MOCK_HEADERS=(); MOCK_EXIT=(); MOCK_ADVANCE=()
      IN_FAIL_ON=$policy
      IN_TIMEOUT=10
      [ "$scenario" != tie ] || IN_TIMEOUT=40
      enqueue_response 200 "$(oidc_body)"
      enqueue_response 202 "$(start_body)"
      case "$scenario" in
        sleep) enqueue_response 401 '{"error":"invalid token"}' '' 0 5 ;;
        request)
          enqueue_response 404 '{"error":"run not found"}'
          enqueue_response 000 '' '' 124 5 ;;
        retry_after) enqueue_response 403 '{"error":"permission denied"}' $'Retry-After: 120\r\n' ;;
        tie) enqueue_response 401 '{"error":"invalid token"}' $'Retry-After: 40\r\n' ;;
      esac
      run run_action
      if [ "$policy" = never ]; then
        [ "$status" -eq 0 ]
        [[ "$output" == *"::warning::Timed out while waiting for the Macroscope agent run."* ]]
      else
        [ "$status" -eq 1 ]
        [[ "$output" == *"::error::Timed out while waiting for the Macroscope agent run."* ]]
      fi
    done
  done
}

# Requirement: a long normal poll interval must still allow recovery attempts
# within the transient authentication grace period.
@test "long poll interval still retries transient rejection" {
  sleep() { SECONDS=$((SECONDS + $1)); }
  IN_POLL_INTERVAL=60
  enqueue_response 401 '{"error":"invalid token"}'
  enqueue_response 200 "$(success_body)"
  run poll_run "$(run_id)" "$(jwt)" "$RUNNER_TEMP/body" "$RUNNER_TEMP/headers" "$RUNNER_TEMP/config" "$((SECONDS + 300))"
  [ "$status" -eq 0 ]
  [ "$(cat "$MOCK_INDEX_FILE")" -eq 2 ]
}
