#!/usr/bin/env bash
# Runs run.sh against stand-ins for curl and gh. Nothing leaves the machine.
set -u

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
failures=0

check() {
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected [$3], got [$2]"
        failures=$((failures + 1))
    fi
}

contains() {
    if grep -qF -- "$3" "$2"; then
        echo "ok   $1"
    else
        echo "FAIL $1: [$3] is not in $2"
        failures=$((failures + 1))
    fi
}

lacks() {
    if grep -qF -- "$3" "$2"; then
        echo "FAIL $1: [$3] is in $2"
        failures=$((failures + 1))
    else
        echo "ok   $1"
    fi
}

cat > "$work/bin/gh" << 'EOF'
#!/bin/bash
echo "gh $*" >> "$WORK/log"
case "$1 $2" in
    "pr diff") echo '+ <h2>Saved filters</h2>' ;;
    "pr view") echo 7 ;;
    "issue view") printf 'Issue title\nIssue body $(touch %s/pwned-issue)\n' "$WORK" ;;
    "pr comment")
        shift 2
        while [ $# -gt 0 ]; do
            [ "$1" = "--body-file" ] && cp "$2" "$WORK/created.md"
            shift
        done
        ;;
    "api repos/acme/app/issues/42/comments")
        # Pages of comments, the same way gh prints them through --jq.
        printf '%s\n' "$COMMENT_IDS"
        ;;
    "api --method")
        echo "$*" > "$WORK/patched"
        for arg in "$@"; do
            case "$arg" in
                body=@*) cp "${arg#body=@}" "$WORK/patched.md" ;;
            esac
        done
        ;;
esac
EOF

cat > "$work/bin/curl" << 'EOF'
#!/bin/bash
echo "curl $*" >> "$WORK/log"
args=("$@")
out=""
data=""
for ((i = 0; i < ${#args[@]}; i++)); do
    case "${args[$i]}" in
        --output) out="${args[$((i + 1))]}" ;;
        --data-binary) data="${args[$((i + 1))]#@}" ;;
    esac
done
if [ -n "$data" ]; then
    cp "$data" "$WORK/request.json"
    echo '{"id":"run-1","status":"pending"}' > "$out"
    printf 202
else
    cat "$WORK/run.json" > "$out"
    printf 200
fi
EOF
chmod +x "$work/bin/gh" "$work/bin/curl"

# A title built to break naive shell handling and workflow commands.
cat > "$work/event.json" << EOF
{"pull_request":{"number":42,"title":"\$(touch $work/pwned-title) \`touch $work/pwned-tick\` ::set-output name=x::y","body":"Body with \"quotes\" and \$HOME\nsecond line","head":{"sha":"abc1234def"}}}
EOF

cat > "$work/run.json" << 'EOF'
{"id":"run-1","status":"completed","failure_reason":null,
 "summary":{"not_checkable":[{"claim":"Faster | pages","reason":"Timing, see [the docs](https://evil.example.com)"}]},
 "checks":[
  {"status":"bug","title":"Projects list @octocat","verdict_reason":"Not claimed <img src=x> ![pixel](https://evil.example.com/t.gif) [click me](https://evil.example.com) see https://evil.example.com or www.evil.example.com"},
  {"status":"kept","title":"Saved [filters](https://evil.example.com)","proves_change":true},
  {"status":"kept","title":"Plain","proves_change":null},
  {"status":"passed","title":"Home"}
 ]}
EOF

export PATH="$work/bin:$PATH" WORK="$work" COMMENT_IDS=""
export GITHUB_EVENT_PATH="$work/event.json" GITHUB_OUTPUT="$work/output" GITHUB_STEP_SUMMARY="$work/summary" GITHUB_REPOSITORY=acme/app GITHUB_ACTION_PATH="$here"
export SHARKQA_API_URL=https://sharkqa.example.com/ SHARKQA_API_TOKEN=tok SHARKQA_PROJECT=abc SHARKQA_PREVIEW_URL=https://pr.example.com
export SHARKQA_ENVIRONMENT_ID=5 SHARKQA_BASE_ENVIRONMENT_ID= SHARKQA_WAIT=true SHARKQA_POLL_INTERVAL_SECONDS=0 SHARKQA_TIMEOUT_MINUTES=1 SHARKQA_FAIL_ON_BUG=true SHARKQA_COMMENT=true GH_TOKEN=x

run() {
    bash "$here/run.sh" > "$work/stdout" 2> "$work/stderr"
    echo $?
}

check 'a bug fails the job' "$(run)" 1
check 'title reaches the request as text' "$(jq -r '.title' "$work/request.json" | cut -c1-8)" '$(touch '
check 'number is sent' "$(jq -r '.number' "$work/request.json")" 42
check 'nothing in the text ran' "$(ls "$work" | grep -c pwned)" 0
contains 'the run is reported' "$work/output" 'bugs=1'
contains 'the summary has the bug' "$work/summary" 'Projects list'
lacks 'no mention' "$work/summary" '@octocat'
lacks 'no raw html' "$work/summary" '<img'
lacks 'no image' "$work/summary" '![pixel]('
lacks 'no link' "$work/summary" '[click me]('
lacks 'no link in a title' "$work/summary" '[filters]('
lacks 'no link in not checkable' "$work/summary" '[the docs]('
lacks 'no bare address' "$work/summary" 'https://evil'
lacks 'no bare www address' "$work/summary" 'www.evil'
lacks 'nothing from the pull request on stdout' "$work/stdout" 'set-output'

# With no comment of ours, one is created, and nothing is edited.
contains 'a comment is created' "$work/created.md" 'sharkqa-auto-tests'
lacks 'the last comment is not edited blindly' "$work/log" '--edit-last'
check 'nothing was patched' "$(test -e "$work/patched" && echo yes || echo no)" no

# Only a comment carrying the marker gets updated.
rm -f "$work/created.md"
export COMMENT_IDS=$'111\n222'
run > /dev/null
contains 'it looks through the comments for the marker' "$work/log" 'api repos/acme/app/issues/42/comments'
contains 'the search is for the marker' "$work/log" 'sharkqa-auto-tests'
contains 'from its own author only' "$work/log" '.user.login == $ENV.SHARKQA_COMMENT_AUTHOR'
contains 'the newest marked comment is the one updated' "$work/patched" 'repos/acme/app/issues/comments/222'
contains 'it is sent the report' "$work/patched.md" 'SharkQA Auto Tests'
check 'no second comment' "$(test -e "$work/created.md" && echo yes || echo no)" no
export COMMENT_IDS=""

check 'a bug can be allowed' "$(SHARKQA_FAIL_ON_BUG=false SHARKQA_COMMENT=false run)" 0
check 'it can start and not wait' "$(SHARKQA_WAIT=false run)" 0
contains 'not waiting reports pending' "$work/output" 'status=pending'

# A closed pull request only tells SharkQA whether it merged, and needs no preview.
cat > "$work/bin/curl" << 'EOF'
#!/bin/bash
echo "curl $*" >> "$WORK/log"
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    case "${args[$i]}" in
        --output) out="${args[$((i + 1))]}" ;;
        --data-binary) cp "${args[$((i + 1))]#@}" "$WORK/closed-request.json" ;;
    esac
done
echo '{"merged":true,"checks":1}' > "$out"
printf 200
EOF
chmod +x "$work/bin/curl"
echo '{"action":"closed","pull_request":{"number":42,"merged":true}}' > "$work/merged-event.json"
echo '{"action":"closed","pull_request":{"number":42,"merged":false}}' > "$work/unmerged-event.json"
: > "$work/log"
check 'a merged pull request is reported' "$(GITHUB_EVENT_PATH="$work/merged-event.json" SHARKQA_PREVIEW_URL= run)" 0
contains 'to its closed address' "$work/log" 'https://sharkqa.example.com/api/v1/projects/abc/auto-tests/pull-requests/42/closed'
check 'as merged' "$(jq -r '.merged' "$work/closed-request.json")" true
lacks 'without starting a run' "$work/log" 'pr diff'
check 'an unmerged pull request is reported' "$(GITHUB_EVENT_PATH="$work/unmerged-event.json" SHARKQA_PREVIEW_URL= run)" 0
check 'as not merged' "$(jq -r '.merged' "$work/closed-request.json")" false

cat > "$work/bin/curl" << 'EOF'
#!/bin/bash
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    [ "${args[$i]}" = "--output" ] && out="${args[$((i + 1))]}"
done
echo '{"message":"The preview host must match its PREVIEW_HOSTS variable."}' > "$out"
printf 422
EOF
check 'a refusal fails the job' "$(run)" 1
contains 'and says why' "$work/stderr" 'PREVIEW_HOSTS'

cat > "$work/changed-run.json" << 'EOF'
{"status":"completed","summary":{},"checks":[
 {"title":"Open the Inbox","status":"update_proposed","verdict_reason":"Renamed @team","change":{"before":["Click the \"Inbox\" link.","Expect the title to contain \"Inbox\""],"after":["Click the \"Mailbox\" link."],"outcome":"drafted","landed":false}},
 {"title":"Open labels","status":"update_proposed","verdict_reason":"Moved","change":{"before":["Go to /labels"],"after":["Go to /tags"],"outcome":"published","landed":false}}
]}
EOF
jq -r -f "$here/report.jq" "$work/changed-run.json" > "$work/changed.md"
contains 'a deliberate change is reported' "$work/changed.md" '### Behavior changes'
contains 'with the steps before it' "$work/changed.md" '  - Click the "Inbox" link.'
contains 'and after it' "$work/changed.md" '  - Click the "Mailbox" link.'
contains 'a test someone edited is only suggested an update' "$work/changed.md" 'suggested as a draft'
contains 'an untouched test updates on merge' "$work/changed.md" 'The test updates when this merges.'
lacks 'a reason cannot mention people' "$work/changed.md" '@team'

cat > "$work/agent-run.json" << 'EOF'
{"id":"run-99","status":"completed","summary":{"not_checkable":[{"claim":"Internal refactor","reason":"No UI change"}]},"checks":[
 {"title":"Save settings","start_path":"/settings","goal":"Persist workspace name","status":"bug","verdict_reason":"Save button returned 500 @ops","validation_test_run_id":"tr-42"}
]}
EOF
jq -r --arg app_url "https://app.sharkqa.com" --arg project_sqid "proj1" -f "$here/report.jq" "$work/agent-run.json" > "$work/agent.md"
contains 'includes SharkQA run link' "$work/agent.md" 'https://app.sharkqa.com/projects/proj1/auto-tests/runs/run-99'
contains 'includes validation screenshots link' "$work/agent.md" 'https://app.sharkqa.com/test-runs/tr-42'
contains 'includes copyable agent fix prompt' "$work/agent.md" 'Fix with Claude Code / Codex'
contains 'collapses not-checkable items' "$work/agent.md" '<summary>1 item(s) not checkable in a browser</summary>'
lacks 'bug prompt cannot mention people' "$work/agent.md" '@ops'

echo
if [ "$failures" -gt 0 ]; then
    echo "$failures failed"
    exit 1
fi
echo 'all passed'
