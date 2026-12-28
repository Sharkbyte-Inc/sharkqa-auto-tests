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
    "pr view") case "$*" in *headRefOid*)
        # What it says each time it is asked, where - is nothing.
        if [ -n "${HEADS:-}" ]; then echo x >> "$WORK/heads"; echo "$HEADS" | cut -d' ' -f"$(wc -l < "$WORK/heads" | tr -d ' ')" | tr -d '-'; else echo "${HEAD_SHA-abc1234def}"; fi ;; *) echo 7 ;; esac ;;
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
    "api graphql")
        # Asked before the run and after it, which can differ.
        echo x >> "$WORK/asked"
        cat "$WORK/deployments-$(wc -l < "$WORK/asked" | tr -d " ").json" 2> /dev/null || cat "$WORK/deployments-last.json" 2> /dev/null || exit 1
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
printf '#!/bin/bash\nexit 0\n' > "$work/bin/sleep"
chmod +x "$work/bin/gh" "$work/bin/curl" "$work/bin/sleep"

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

cp "$work/run.json" "$work/saved.json"
echo '{"id":"run-1","status":"cancelled","checks":[]}' > "$work/run.json"
check 'cancellation cannot pass CI' "$(run)" 1
cp "$work/saved.json" "$work/run.json"
: > "$work/output"
: > "$work/summary"
check 'a bug fails the job' "$(run)" 1
check 'title reaches the request as text' "$(jq -r '.title' "$work/request.json" | cut -c1-8)" '$(touch '
check 'number is sent' "$(jq -r '.number' "$work/request.json")" 42
contains 'and so is what it changes' "$work/request.json" 'Saved filters</h2>'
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
contains 'a comment is created for its environment' "$work/created.md" '<!-- sharkqa-auto-tests 5: -->'
lacks 'the last comment is not edited blindly' "$work/log" '--edit-last'
check 'nothing was patched' "$(test -e "$work/patched" && echo yes || echo no)" no

# Only a comment carrying the marker gets updated.
rm -f "$work/created.md"
export COMMENT_IDS=$'111\n222'
run > /dev/null
contains 'it looks through the comments for the marker' "$work/log" 'api repos/acme/app/issues/42/comments'
contains 'the search is for the marker' "$work/log" 'contains($ENV.SHARKQA_MARKER)'
contains 'from its own author only' "$work/log" '.user.login == $ENV.SHARKQA_COMMENT_AUTHOR'
contains 'the newest marked comment is the one updated' "$work/patched" 'repos/acme/app/issues/comments/222'
contains 'it is sent the report' "$work/patched.md" 'SharkQA Auto Tests'
check 'no second comment' "$(test -e "$work/created.md" && echo yes || echo no)" no
export COMMENT_IDS=""
SHARKQA_COMMENT_NAME='admin --> @team' run > /dev/null
contains 'a named job has a comment of its own' "$work/created.md" '<!-- sharkqa-auto-tests 5: admin - team -->'
contains 'and says which it is' "$work/created.md" 'SharkQA Auto Tests: admin'
rm -f "$work/created.md"
SHARKQA_ENVIRONMENT_ID= run > /dev/null
contains 'with no environment named the marker is the plain one' "$work/created.md" '<!-- sharkqa-auto-tests -->'
rm -f "$work/created.md"
check 'an earlier commit still gets its own result' "$(HEAD_SHA=fff9999 run)" 1
check 'but not checks of what the newest changes' "$(jq -r '.diff + .issue_text' "$work/request.json")" ''
contains 'which is said' "$work/stderr" 'at another commit by now'
check 'but does not comment over the newest' "$(test -e "$work/created.md" && echo yes || echo no)" no
run > /dev/null
contains 'the newest one has its linked issues' "$work/request.json" 'Issue title'
rm -f "$work/created.md"
check 'nor when the newest commit cannot be read' "$(HEAD_SHA= run > /dev/null; test -e "$work/created.md" && echo yes || echo no)" no

rm -f "$work/heads"
check 'asked again before it comments, it may be another' "$(HEADS='abc1234def - fff9999' run > /dev/null; test -e "$work/created.md" && echo yes || echo no) $(wc -l < "$work/heads" | tr -d ' ')" 'no 3'
rm -f "$work/heads"
check 'or still this one' "$(HEADS='abc1234def - abc1234def' run > /dev/null; test -e "$work/created.md" && echo yes || echo no)" yes
rm -f "$work/created.md"

# Nothing checked is not a pass, even where a bug is allowed.
echo '{"id":"run-1","status":"completed","summary":{},"checks":[{"status":"inconclusive","title":"Home"}]}' > "$work/run.json"
check 'nothing verified fails the job' "$(SHARKQA_FAIL_ON_BUG=false SHARKQA_COMMENT=false run)" 1
echo '{"id":"run-1","status":"completed","summary":{},"checks":[{"status":"discarded","title":"Home"}]}' > "$work/run.json"
check 'only unproven checks fail the job' "$(SHARKQA_COMMENT=false run)" 1
echo '{"id":"run-1","status":"completed","summary":{},"checks":[{"status":"discarded","title":"Home"},{"status":"kept","title":"Inbox"}]}' > "$work/run.json"
check 'one proven check is enough' "$(SHARKQA_COMMENT=false run)" 0
echo '{"id":"run-1","status":"completed","summary":{"sign_in_failed":"The account was refused."},"checks":[{"status":"passed","title":"Home"}]}' > "$work/run.json"
check 'a failed sign-in fails the job' "$(SHARKQA_COMMENT=false run)" 1
echo '{"id":"run-1","status":"completed","summary":{"preview_replaced":true},"checks":[{"status":"passed","title":"Home"}]}' > "$work/run.json"
check 'a preview replaced by another commit fails the job' "$(SHARKQA_COMMENT=false run)" 1
contains 'and says so' "$work/summary" 'Another commit replaced this preview'
echo '{"id":"run-1","status":"completed","summary":{},"checks":[{"status":"kept","title":"Home"},{"status":"discarded","title":"Unanswered rewrite","replacement":true}]}' > "$work/run.json"
: > "$work/summary"
SHARKQA_COMMENT=false run > /dev/null
check 'a replacement that was discarded is not listed' "$(grep -c 'Unanswered rewrite' "$work/summary")" 0
echo '{"id":"run-1","status":"completed","summary":{},"checks":[]}' > "$work/run.json"
check 'nothing to check passes' "$(SHARKQA_COMMENT=false run)" 0
echo '{"id":"run-1","status":"completed","summary":{"not_created":1,"rejected":[{"title":"Dashboard","reason":"No test account could sign in."},{"title":"Known","reason":"Covered.","covered":true}]},"checks":[]}' > "$work/run.json"
check 'planned checks that could not be created fail the job' "$(SHARKQA_COMMENT=false run)" 1
contains 'and the summary says why' "$work/summary" 'Dashboard: No test account could sign in.'
cp "$work/saved.json" "$work/run.json"

check 'a bug can be allowed' "$(SHARKQA_FAIL_ON_BUG=false SHARKQA_COMMENT=false run)" 0
# The step of the workflow in the README that finds the preview, against made up deployments.
sed -n '/^        run: |$/,/^      - uses:/p' "$here/README.md" | sed '1d;$d;s/^          //' > "$work/preview.sh"
mkdir -p "$work/preview-bin"
cat > "$work/preview-bin/gh" << 'EOF'
#!/bin/bash
[ "$1 $2" = 'api graphql' ] || exit 1
jq -r "${@: -1}" "$WORK/deployments.json"
EOF
printf '#!/bin/bash\nexit 0\n' > "$work/preview-bin/sleep"
chmod +x "$work/preview-bin/gh" "$work/preview-bin/sleep"
# at MINUTE STATE [ADDRESS], one status. deployed SHA STATUS..., one deployment. preview DEPLOYMENT..., what the step finds for aaa.
at() { echo "{\"createdAt\":\"2026-01-01T00:$1:00Z\",\"state\":\"$2\",\"environmentUrl\":\"https://${3:-branch}.example.com\"}"; }
deployed() { local sha="$1"; shift; printf '%s\n' "$@" | jq -sc --arg sha "$sha" '{commitOid: $sha, statuses: {nodes: .}}'; }
preview() {
    : > "$work/preview.out"
    printf '%s\n' "$@" | jq -s '{data: {repository: {deployments: {nodes: .}}}}' > "$work/deployments.json"
    PATH="$work/preview-bin:$PATH" SHA=aaa REPO=app GITHUB_REPOSITORY_OWNER=acme PREVIEW_ENV=Preview GITHUB_OUTPUT="$work/preview.out" bash -e "$work/preview.sh" 2> "$work/preview.err"
    cat "$work/preview.out"
}
found=url=https://branch.example.com
a="$(deployed aaa "$(at 10 SUCCESS)" "$(at 05 IN_PROGRESS)")"
check 'the preview of the commit is found' "$(preview "$a")" "$found"
check 'another commit at another address does not matter' "$(preview "$(deployed bbb "$(at 20 SUCCESS other)")" "$a")" "$found"
check 'nor one that failed or is not there yet' "$(preview "$(deployed bbb "$(at 20 FAILURE)")" "$(deployed ccc "$(at 21 IN_PROGRESS)")" "$a")" "$found"
check 'an address that shows another commit since is not used' "$(preview "$(deployed bbb "$(at 20 SUCCESS)")" "$a")" ''
check 'nor if that one was taken down later' "$(preview "$(deployed bbb "$(at 20 SUCCESS)" "$(at 21 INACTIVE)")" "$a")" ''
check 'nor if its address is written another way' "$(preview "$(deployed bbb "$(at 20 SUCCESS)" | sed 's#https://branch.example.com#https://Branch.example.com:443/#')" "$a")" ''
at_path() { deployed "$1" "$(at "$2" SUCCESS)" | sed "s#https://branch.example.com#$3#"; }
check 'nor with the usual port before a path' "$(preview "$(at_path bbb 20 https://Branch.example.com.:443/app/)" "$(at_path aaa 10 https://branch.example.com/app)")" ''
check 'nor with that port written with a zero' "$(preview "$(at_path bbb 20 https://branch.example.com:0443/app)" "$(at_path aaa 10 https://branch.example.com/app)")" ''
check 'a path in other letters is another place' "$(preview "$(at_path bbb 20 https://branch.example.com/App)" "$(at_path aaa 10 https://branch.example.com/app)")" "$found/app"
check 'and so is another port' "$(preview "$(at_path bbb 20 https://branch.example.com:8443)" "$a")" "$found"
check 'an older deployment that finished later counts too' "$(preview "$a" "$(deployed bbb "$(at 01 PENDING)" "$(at 20 SUCCESS)")")" ''
check 'two that finished together are not guessed at' "$(preview "$(deployed bbb "$(at 10 SUCCESS)")" "$a")" ''
check 'the commit put back there is found' "$(preview "$(deployed aaa "$(at 30 SUCCESS)")" "$(deployed bbb "$(at 20 SUCCESS)")" "$a")" "$found"
check 'while that is still being built it waits' "$(preview "$(deployed aaa "$(at 30 IN_PROGRESS)")" "$(deployed bbb "$(at 20 SUCCESS)")" "$a")" ''
check 'nor one that went down in the same second' "$(preview "$(deployed aaa "$(at 10 SUCCESS)" "$(at 10 INACTIVE)")")" ''
check 'nor an earlier one of the same commit after that' "$(preview "$(deployed aaa "$(at 20 SUCCESS)" "$(at 21 INACTIVE)")" "$a")" ''
contains 'and it says why' "$work/preview.err" 'Another deployment has taken its address.'
preview "$(deployed bbb "$(at 10 SUCCESS)")" > /dev/null
contains 'also if there is none' "$work/preview.err" 'no successful deployment'
check 'a preview that was taken down is not used' "$(preview "$(deployed aaa "$(at 10 SUCCESS)" "$(at 11 INACTIVE)")")" ''

# With the environment named, GitHub is asked again before the run is reported.
asked() { rm -f "$work/asked" "$work"/deployments-*.json; : > "$work/summary"; for n in "$@"; do printf '%s' "$n" > "$work/deployments-$((++i)).json"; done; i=0; }
history() { printf '%s\n' "$@" | jq -s '{data: {repository: {deployments: {nodes: .}}}}'; }
i=0
passes='{"id":"run-1","status":"completed","summary":{},"checks":[{"status":"passed","title":"Home"}]}'
recheck() { echo "$passes" > "$work/run.json"; SHARKQA_PREVIEW_URL=https://branch.example.com SHARKQA_PREVIEW_ENVIRONMENT=Preview SHARKQA_COMMENT=false run; }
mine="$(deployed abc1234def "$(at 10 SUCCESS)")"
asked "$(history "$mine")" "$(history "$mine" "$(deployed bbb "$(at 09 SUCCESS)")" "$(deployed ccc "$(at 30 SUCCESS other)")")"
check 'a preview that stayed passes' "$(recheck)" 0
asked "$(history "$mine")" "$(history "$mine" "$(deployed bbb "$(at 01 PENDING)" "$(at 20 SUCCESS)")")"
check 'one given to another commit during the run does not' "$(recheck)" 1
contains 'and the report says so' "$work/summary" 'Another commit replaced this preview'
asked "$(history "$mine")" "$(history "$mine" "$(at_path bbb 20 https://Branch.example.com.:443/)" "$(at_path ccc 20 https://branch.example.com/Other)")"
check 'nor if that address is written another way' "$(recheck)" 1
asked "$(history "$mine")" "$(history "$mine" "$(at_path bbb 20 https://branch.example.com:0443)")"
check 'nor with a zero before the usual port' "$(recheck)" 1
asked "$(history "$mine")" "$(history "$mine" "$(at_path ccc 20 https://branch.example.com/Other)")"
check 'another path there does not matter' "$(recheck)" 0
asked "$(history "$mine")" "$(history "$(deployed abc1234def "$(at 30 SUCCESS)")" "$mine" "$(deployed bbb "$(at 20 SUCCESS)")")"
check 'nor if the commit was put back since' "$(recheck)" 1
asked "$(history "$mine")"
check 'nor if GitHub cannot be asked' "$(recheck)" 1
contains 'and the report says that' "$work/summary" 'GitHub did not confirm'
asked "$(history "$mine")" "$(history "$(deployed abc1234def "$(at 10 SUCCESS)" "$(at 20 INACTIVE)")")"
check 'nor one taken down during the run' "$(recheck)" 1
contains 'and the report says it is inactive' "$work/summary" 'deployment inactive'
asked "$(history "$mine")" "$(history "$(deployed abc1234def "$(at 20 SUCCESS)" "$(at 21 INACTIVE)")" "$mine")"
check 'nor if a newer deployment of the same commit was taken down' "$(recheck)" 1
asked "$(history "$mine")" "$(history "$(deployed ccc "$(at 30 SUCCESS other)")")"
check 'nor if GitHub no longer lists its deployment' "$(recheck)" 1
asked "$(history "$mine")" "$(history "$(deployed abc1234def "$(at 30 SUCCESS)")" "$(deployed abc1234def "$(at 10 SUCCESS)" "$(at 30 INACTIVE)")")"
check 'the same commit deployed there again still passes' "$(recheck)" 0
starts() { asked "$1"; : > "$work/log"; recheck; grep -c 'data-binary' "$work/log" || true; }
check 'nothing starts for a preview that never showed it' "$(starts "$(history "$(deployed bbb "$(at 10 SUCCESS)")")")" $'1\n0'
check 'nor for one that shows another commit by now' "$(starts "$(history "$mine" "$(deployed bbb "$(at 20 SUCCESS)")")")" $'1\n0'
check 'nor for one whose newer deployment was taken down' "$(starts "$(history "$(deployed abc1234def "$(at 20 SUCCESS)" "$(at 21 INACTIVE)")" "$mine")")" $'1\n0'
check 'nor for one taken over between two of its own' "$(starts "$(history "$(deployed abc1234def "$(at 30 SUCCESS)" "$(at 31 INACTIVE)")" "$(deployed bbb "$(at 20 SUCCESS)")" "$mine")")" $'1\n0'
check 'nor for one that was taken down' "$(starts "$(history "$(deployed abc1234def "$(at 10 SUCCESS)" "$(at 11 INACTIVE)")")")" $'1\n0'
rm -f "$work/bin/sleep"
cp "$work/saved.json" "$work/run.json"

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
echo '{"action":"closed","pull_request":{"number":42,"merged":true,"head":{"sha":"abc1234def"}}}' > "$work/merged-event.json"
echo '{"action":"closed","pull_request":{"number":42,"merged":false}}' > "$work/unmerged-event.json"
: > "$work/log"
check 'a merged pull request is reported' "$(GITHUB_EVENT_PATH="$work/merged-event.json" SHARKQA_PREVIEW_URL= run)" 0
contains 'to its closed address' "$work/log" 'https://sharkqa.example.com/api/v1/projects/abc/auto-tests/pull-requests/42/closed'
check 'as merged' "$(jq -r '.merged' "$work/closed-request.json")" true
check 'at the commit it was at' "$(jq -r '.sha' "$work/closed-request.json")" abc1234def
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
 {"title":"Open labels","status":"update_proposed","verdict_reason":"Moved","change":{"before":["Go to /labels"],"after":["Go to /tags"],"outcome":"published","landed":false}},
 {"title":"Open labels again","status":"kept","replacement":true}
]}
EOF
jq -r -f "$here/report.jq" "$work/changed-run.json" > "$work/changed.md"
contains 'a deliberate change is reported' "$work/changed.md" '### Behavior changes'
check 'and not also as a new test' "$(grep -c 'New tests\|again' "$work/changed.md")" 0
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
