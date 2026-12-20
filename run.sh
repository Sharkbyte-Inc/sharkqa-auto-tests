#!/usr/bin/env bash
# Sends a pull request to SharkQA, waits for the run, and reports it.
#
# Pull request text is untrusted. It is only ever read by jq into files, and only
# reaches curl as a file, so nothing in it can be expanded by this script. The report
# goes to files too: GITHUB_STEP_SUMMARY and a comment body, never to stdout, where a
# crafted check title could be read as a workflow command.
set -euo pipefail

: "${SHARKQA_API_URL:?}" "${SHARKQA_API_TOKEN:?}" "${SHARKQA_PROJECT:?}" "${GITHUB_EVENT_PATH:?}"

api="${SHARKQA_API_URL%/}/api/v1/projects/${SHARKQA_PROJECT}/auto-tests"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

number="$(jq -r '.pull_request.number // empty' "$GITHUB_EVENT_PATH")"
case "$number" in
    '' | *[!0-9]*)
        echo "This action runs on pull_request events." >&2
        exit 1
        ;;
esac

request() {
    curl --silent --show-error --location --max-time 60 \
        --header "Authorization: Bearer ${SHARKQA_API_TOKEN}" \
        --header 'Accept: application/json' \
        "$@"
}

# A closed pull request tells SharkQA whether its change reached the base branch. Its
# kept checks then guard other pull requests, or go if it never merged.
if [ "$(jq -r '.action // empty' "$GITHUB_EVENT_PATH")" = "closed" ]; then
    jq -n --argjson merged "$(jq '.pull_request.merged == true' "$GITHUB_EVENT_PATH")" '{merged: $merged}' > "$work/closed.json"
    status_code="$(request --output "$work/closed_response.json" --write-out '%{http_code}' \
        --header 'Content-Type: application/json' \
        --data-binary "@$work/closed.json" \
        "$api/pull-requests/$number/closed")"

    if [ "$status_code" != "200" ]; then
        echo "SharkQA refused the closed pull request, with status $status_code." >&2
        exit 1
    fi

    echo "Told SharkQA that pull request $number closed."
    exit 0
fi

: "${SHARKQA_PREVIEW_URL:?}"

jq -r '.pull_request.title // ""' "$GITHUB_EVENT_PATH" > "$work/title"
jq -r '.pull_request.body // ""' "$GITHUB_EVENT_PATH" > "$work/body"

# Best effort: a run with only the title and body is still worth having.
gh pr diff "$number" --repo "$GITHUB_REPOSITORY" > "$work/diff" 2> /dev/null || : > "$work/diff"

: > "$work/issues"
gh pr view "$number" --repo "$GITHUB_REPOSITORY" --json closingIssuesReferences \
    --jq '.closingIssuesReferences[].number' 2> /dev/null > "$work/issue_numbers" || : > "$work/issue_numbers"
while IFS= read -r issue; do
    case "$issue" in
        '' | *[!0-9]*) continue ;;
    esac
    gh issue view "$issue" --repo "$GITHUB_REPOSITORY" --json title,body \
        --jq '.title + "\n" + (.body // "")' >> "$work/issues" 2> /dev/null || true
done < "$work/issue_numbers"

# Past these sizes the server would refuse the request, and it only reads the start.
# Truncate by Unicode characters via jq so multi-byte UTF-8 sequences are never split.
truncate_to() {
    jq -Rsr --argjson max "$1" '.[0:$max]' "$2" > "$2.cut" && mv "$2.cut" "$2"
}
truncate_to 200000 "$work/body"
truncate_to 200000 "$work/issues"
truncate_to 1000000 "$work/diff"

jq -n \
    --arg preview_url "$SHARKQA_PREVIEW_URL" \
    --argjson number "$number" \
    --arg sha "$(jq -r '.pull_request.head.sha // empty' "$GITHUB_EVENT_PATH")" \
    --arg environment_id "${SHARKQA_ENVIRONMENT_ID:-}" \
    --arg base_environment_id "${SHARKQA_BASE_ENVIRONMENT_ID:-}" \
    --rawfile title "$work/title" \
    --rawfile body "$work/body" \
    --rawfile issue_text "$work/issues" \
    --rawfile diff "$work/diff" \
    '{preview_url: $preview_url, number: $number, title: ($title | rtrimstr("\n")), body: $body, issue_text: $issue_text, diff: $diff}
     + (if $sha != "" then {sha: $sha} else {} end)
     + (if $environment_id != "" then {environment_id: ($environment_id | tonumber)} else {} end)
     + (if $base_environment_id != "" then {base_environment_id: ($base_environment_id | tonumber)} else {} end)' \
    > "$work/request.json"

status_code="$(request --output "$work/start.json" --write-out '%{http_code}' \
    --header 'Content-Type: application/json' \
    --data-binary "@$work/request.json" \
    "$api/pull-requests")"

if [ "$status_code" != "202" ]; then
    echo "SharkQA refused the run, with status $status_code." >&2
    jq -r '.error // .message // "No details."' "$work/start.json" >&2 || true
    exit 1
fi

run_id="$(jq -r '.id' "$work/start.json")"
echo "run_id=$run_id" >> "$GITHUB_OUTPUT"
echo "Started SharkQA run $run_id."

if [ "${SHARKQA_WAIT:-true}" != "true" ]; then
    {
        echo "status=pending"
        echo "bugs=0"
    } >> "$GITHUB_OUTPUT"
    exit 0
fi

deadline=$(($(date +%s) + ${SHARKQA_TIMEOUT_MINUTES:-45} * 60))
status="pending"
while :; do
    code="$(request --output "$work/run.json" --write-out '%{http_code}' "$api/runs/$run_id" || echo 000)"

    if [ "$code" = "200" ]; then
        status="$(jq -r '.status' "$work/run.json")"
        case "$status" in
            completed | failed | cancelled) break ;;
        esac
    fi

    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "Timed out waiting for SharkQA run $run_id." >&2
        {
            echo "status=$status"
            echo "bugs=0"
        } >> "$GITHUB_OUTPUT"
        exit 1
    fi

    sleep "${SHARKQA_POLL_INTERVAL_SECONDS:-20}"
done

bugs="$(jq '[.checks[] | select(.status == "bug" and (.dismissed // false | not))] | length' "$work/run.json")"

jq -r \
    --arg app_url "${SHARKQA_API_URL%/}" \
    --arg project_sqid "$SHARKQA_PROJECT" \
    -f "$GITHUB_ACTION_PATH/report.jq" \
    "$work/run.json" > "$work/report.md"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    cat "$work/report.md" >> "$GITHUB_STEP_SUMMARY"
fi

if [ "${SHARKQA_COMMENT:-true}" = "true" ]; then
    # Only ever a comment this identity posted that carries the marker. The last comment
    # on a pull request could be anybody's, anyone can paste the marker, and this token
    # can usually edit either.
    export SHARKQA_COMMENT_AUTHOR="${SHARKQA_COMMENT_AUTHOR:-github-actions[bot]}"
    comment_id="$(gh api "repos/$GITHUB_REPOSITORY/issues/$number/comments" --paginate \
        --jq '.[] | select(.user.login == $ENV.SHARKQA_COMMENT_AUTHOR and (.body | contains("<!-- sharkqa-auto-tests -->"))) | .id' 2> /dev/null | tail -n 1 || true)"

    case "$comment_id" in
        '' | *[!0-9]*)
            gh pr comment "$number" --repo "$GITHUB_REPOSITORY" --body-file "$work/report.md" > /dev/null 2>&1 \
                || echo "Could not comment on the pull request." >&2
            ;;
        *)
            gh api --method PATCH "repos/$GITHUB_REPOSITORY/issues/comments/$comment_id" -F "body=@$work/report.md" > /dev/null 2>&1 \
                || echo "Could not update the comment on the pull request." >&2
            ;;
    esac
fi

{
    echo "status=$status"
    echo "bugs=$bugs"
} >> "$GITHUB_OUTPUT"

echo "SharkQA run $status with $bugs possible bug(s)."

if [ "$status" = "failed" ]; then
    jq -r '.failure_reason // "The run failed."' "$work/run.json" > "$work/reason"
    echo "The SharkQA run failed. See the job summary." >&2
    exit 1
fi

if [ "$bugs" -gt 0 ] && [ "${SHARKQA_FAIL_ON_BUG:-true}" = "true" ]; then
    exit 1
fi
