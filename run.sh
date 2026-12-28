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
    jq '{merged: (.pull_request.merged == true)} + (if (.pull_request.head.sha // "") != "" then {sha: .pull_request.head.sha} else {} end)' "$GITHUB_EVENT_PATH" > "$work/closed.json"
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

sha="$(jq -r '.pull_request.head.sha // empty' "$GITHUB_EVENT_PATH")"

# What GitHub says the preview's address shows: "shown TIME" if that is this commit, and
# otherwise none, ended or replaced. With a time, any other commit there since then counts.
# Nothing at all if GitHub cannot be asked. The workflow that finds the preview goes by the same.
preview_now() {
    gh api graphql -f owner="${GITHUB_REPOSITORY%%/*}" -f repo="${GITHUB_REPOSITORY#*/}" -f env="$SHARKQA_PREVIEW_ENVIRONMENT" -f query='
        query($owner: String!, $repo: String!, $env: String!) {
          repository(owner: $owner, name: $repo) {
            deployments(environments: [$env], first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {
              nodes { commitOid statuses(first: 100) { nodes { state environmentUrl createdAt } } }
            }
          }
        }' 2> /dev/null > "$work/deployments.json" || return 1
    jq -r --arg url "$SHARKQA_PREVIEW_URL" --arg sha "$sha" --arg since "${1:-}" '
        def place: sub("/+$"; "") | (capture("^(?<scheme>[^:]+)://(?<host>[^/?#]+)(?<rest>.*)$")
          | (.scheme | ascii_downcase) + "://" + (.host | ascii_downcase | sub("[.]+:"; ":") | sub(":0*(?<port>[0-9]*)$"; ":" + .port) | sub(":(443)?$"; "") | sub("[.]+$"; "")) + .rest) // .;
        [.data.repository.deployments.nodes[] | .commitOid as $commit | .statuses.nodes as $all
          | ([$all[] | select(.state == "INACTIVE" or .state == "ERROR" or .state == "FAILURE") | .createdAt] | max // "") as $ended
          | $all[] | select(.state == "SUCCESS" and .environmentUrl != null and (.environmentUrl | place) == ($url | place))
          | {sha: $commit, at: .createdAt, up: (.createdAt > $ended)}] as $shown
        | [$shown[] | select(.sha == $sha)] as $mine
        | ([$mine[] | select(.up) | .at] | max) as $up
        | (if $since != "" then $since else $up // ([$mine[].at] | max) end) as $from
        | if ($mine | length) == 0 then "none"
          elif any($shown[]; .sha != $sha and .at >= $from) then "replaced"
          elif $up == null or any($mine[]; (.up | not) and .at >= $up) then "ended"
          else "shown \($up)" end' "$work/deployments.json" 2> /dev/null
}

# Before anything starts, so that what is deployed there from now on is noticed at the end.
shown_since=""
if [ -n "${SHARKQA_PREVIEW_ENVIRONMENT:-}" ]; then
    now="$(preview_now || true)"
    case "$now" in
        'shown '*) shown_since="${now#shown }" ;;
        replaced) echo "Another commit has been deployed to this preview since. Nothing was started." >&2 ;;
        ended) echo "GitHub says the deployment of this preview is no longer active. Nothing was started." >&2 ;;
        none) echo "GitHub does not say that this commit was deployed to its preview in that environment. Check preview_environment." >&2 ;;
        *) echo "GitHub could not be asked about the preview. Check that the job has deployments: read." >&2 ;;
    esac
    [ -n "$shown_since" ] || exit 1
fi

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

# Asked once more if GitHub does not answer. Nothing if it still does not.
head_now() {
    local head=""
    for pause in 0 5; do
        sleep "$pause"
        head="$(gh pr view "$number" --repo "$GITHUB_REPOSITORY" --json headRefOid --jq '.headRefOid' 2> /dev/null || true)"
        [ -z "$head" ] || break
    done
    printf '%s' "$head"
}

# Both are of whichever commit is the head by now. If that is another one, they may be about more than this one.
if [ -n "$sha" ]; then
    head="$(head_now)"
    if [ "$head" != "$sha" ]; then
        if [ -n "$head" ]; then
            echo "The pull request is at another commit by now. This one is checked by its title and description only." >&2
        else
            echo "GitHub could not say which commit is the newest, so this one is checked by its title and description only." >&2
        fi
        : > "$work/diff"
        : > "$work/issues"
    fi
fi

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
    --arg sha "$sha" \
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

# SharkQA may not have been told of a deployment that replaced the preview. GitHub was.
if [ -n "$shown_since" ]; then
    now=""
    for _ in 1 2 3; do
        now="$(preview_now "$shown_since" || true)"
        [ -n "$now" ] && break
        sleep 5
    done
    case "$now" in
        'shown '*) what="" ;;
        replaced) what=preview_replaced ;;
        ended) what=preview_ended ;;
        *) what=preview_unconfirmed ;;
    esac
    if [ -n "$what" ]; then
        jq --arg what "$what" '.summary = ((if (.summary | type) == "object" then .summary else {} end) + {($what): true})' "$work/run.json" > "$work/run.checked" \
            && mv "$work/run.checked" "$work/run.json"
    fi
fi

bugs="$(jq '[.checks[] | select(.status == "bug" and (.dismissed // false | not))] | length' "$work/run.json")"

# Each environment a workflow checks reports in a comment of its own, and so does each name.
export SHARKQA_MARKER='<!-- sharkqa-auto-tests -->'
target="${SHARKQA_ENVIRONMENT_ID:-}:${SHARKQA_BASE_ENVIRONMENT_ID:-}"
target="${target//[^0-9:]/}"
name="${SHARKQA_COMMENT_NAME:-}"
name="${name//[^A-Za-z0-9 ._-]/}"
# Two hyphens in a row would end the marker early.
while [[ "$name" == *--* ]]; do
    name="${name//--/-}"
done
if [ -n "$name" ]; then
    target="$target $name"
fi
if [ "$target" != ":" ]; then
    SHARKQA_MARKER="<!-- sharkqa-auto-tests $target -->"
fi

jq -r \
    --arg marker "$SHARKQA_MARKER" \
    --arg name "$name" \
    --arg app_url "${SHARKQA_API_URL%/}" \
    --arg project_sqid "$SHARKQA_PROJECT" \
    -f "$GITHUB_ACTION_PATH/report.jq" \
    "$work/run.json" > "$work/report.md"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    cat "$work/report.md" >> "$GITHUB_STEP_SUMMARY"
fi

# A run of an earlier commit can finish last, and must not replace what is said of the newest.
comment="${SHARKQA_COMMENT:-true}"
if [ "$comment" = "true" ]; then
    head="$(head_now)"
    if [ -z "$head" ]; then
        echo "Could not read the pull request's newest commit, so its comment was left as it is." >&2
        comment=false
    elif [ -n "$sha" ] && [ "$sha" != "$head" ]; then
        echo "The pull request has a newer commit, so this run is not reported in its comment."
        comment=false
    fi
fi

if [ "$comment" = "true" ]; then
    # Only ever a comment this identity posted that carries the marker. The last comment
    # on a pull request could be anybody's, anyone can paste the marker, and this token
    # can usually edit either.
    export SHARKQA_COMMENT_AUTHOR="${SHARKQA_COMMENT_AUTHOR:-github-actions[bot]}"
    comment_id="$(gh api "repos/$GITHUB_REPOSITORY/issues/$number/comments" --paginate \
        --jq '.[] | select(.user.login == $ENV.SHARKQA_COMMENT_AUTHOR and (.body | contains($ENV.SHARKQA_MARKER))) | .id' 2> /dev/null | tail -n 1 || true)"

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

if [ "$status" = "cancelled" ]; then
    echo "SharkQA verification was cancelled. Re-run the check before merging." >&2
    exit 1
fi

if [ "$status" = "failed" ]; then
    jq -r '.failure_reason // "The run failed."' "$work/run.json" > "$work/reason"
    echo "The SharkQA run failed. See the job summary." >&2
    exit 1
fi

# Something had to be checked and nothing was, which must not look like a pass.
if [ "$(jq -r '((.summary.sign_in_failed // "") != "") or (.summary.preview_replaced // false) or (.summary.preview_ended // false) or (.summary.preview_unconfirmed // false) or ((.checks | length) == 0 and (.summary.not_created // 0) > 0) or ((.checks | length) > 0 and ([.checks[].status | select(. == "passed" or . == "flaky" or . == "kept" or . == "update_proposed" or . == "bug")] | length) == 0)' "$work/run.json")" = "true" ]; then
    echo "SharkQA could not verify this pull request. See the job summary." >&2
    exit 1
fi

if [ "$bugs" -gt 0 ] && [ "${SHARKQA_FAIL_ON_BUG:-true}" = "true" ]; then
    exit 1
fi
