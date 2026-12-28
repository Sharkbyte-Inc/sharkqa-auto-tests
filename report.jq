# Turns a generation run into a crisp, agent-ready report for the job summary and PR comment.
# Titles and reasons can quote the pull request or a model, so they are stripped of
# anything that could mention people, close issues, link somewhere, load an image, or
# break out of markdown/tables. A zero width space stops GitHub autolinking bare addresses.
def safe:
    tostring
    | gsub("[\r\n|`]"; " ")
    | gsub("@"; "@​")
    | gsub("<"; "&lt;")
    | gsub("!"; "! ")
    | gsub("\\["; "(")
    | gsub("\\]"; ")")
    | gsub("://"; ":​//")
    | gsub("(?<w>[Ww][Ww][Ww])\\."; "\(.w)​.");

def base_url: ($ARGS.named.app_url // "") | rtrimstr("/");
def project_id: ($ARGS.named.project_sqid // "");

def run_link($id):
    if (base_url != "" and project_id != "" and ($id // "") != "")
    then "\(base_url)/projects/\(project_id)/auto-tests/runs/\($id)"
    else "" end;

def validation_run_link($run_id):
    if (base_url != "" and ($run_id // "") != "")
    then "\(base_url)/test-runs/\($run_id)"
    else "" end;

def row:
    (validation_run_link(.validation_test_run_id)) as $link
    | "| \(.title | safe) | \((.verdict_reason // .discard_reason // "") | safe)"
      + (if $link != "" then " ([Screenshots & logs](\($link)))" else "" end)
      + " |";

def steps($list): ($list // []) | map("  - \(. | safe)") | join("\n");

# What landing a change does to the kept test, said before and after the merge.
def outcome:
    if .landed then
        if .outcome == "published" then "Updated."
        elif .outcome == "drafted" then "Someone edited this test, so the update is waiting as a draft for them to publish or discard."
        elif .outcome == "left_alone" then "This test is locked, has files attached or was changed by someone, so it was left as it was."
        else "" end
    else
        if .outcome == "published" then "The test updates when this merges."
        elif .outcome == "drafted" then "Someone edited this test, so when this merges the update is suggested as a draft rather than replacing their version."
        elif .outcome == "left_alone" then "This test is locked, has files attached or was changed by someone, so it will be left as it is."
        else "" end
    end;

def bug_section($checks; $run_url):
    if ($checks | length) > 0
    then "\n### Possible bugs\n"
        + ($checks | map(
            (validation_run_link(.validation_test_run_id)) as $vlink
            | "\n#### \(.title | safe)\n\n" + (if .passed_on_base then "Passed on base, failed on preview. " else "Preview failure without a confirmed base pass. " end)
            + "\((.verdict_reason // "This check failed on the preview.") | safe)\n"
            + (if $vlink != "" then "\n[View screenshots, video & logs](\($vlink))\n" elif $run_url != "" then "\n[View run details](\($run_url))\n" else "" end)
            + "\n<details>\n<summary>Fix with Claude Code / Codex</summary>\n\n```text\n"
            + "Investigate the failure reported by SharkQA Auto Tests on this PR.\n"
            + "- Flow: \(.title | safe)\n"
            + "- Start path: \((.start_path // "/") | safe)\n"
            + "- Goal: \((.goal // "") | safe)\n"
            + "- Observed failure: \((.verdict_reason // "Failed on preview") | safe)\n"
            + (if $vlink != "" then "- SharkQA evidence: \($vlink)\n" elif $run_url != "" then "- SharkQA run: \($run_url)\n" else "" end)
            + "\nReproduce the failure, check whether this PR caused it, and fix any confirmed regression.\n"
            + "```\n</details>\n"
          ) | join(""))
    else "" end;

def changes($checks):
    if ($checks | length) > 0
    then "\n### Behavior changes\n\nThis pull request changes what these kept tests expect, and each was rewritten to match. If a change was not meant, this is the bug.\n"
        + ($checks | map(
            "\n**\(.title | safe)**: \((.verdict_reason // "") | safe)\n\n"
            + "- Before:\n\(steps(.change.before))\n"
            + (if .change.after then "- After:\n\(steps(.change.after))\n" else "" end)
            + (if .change then (.change | outcome) as $o | if $o != "" then "\n\($o)\n" else "" end else "" end)
          ) | join(""))
    else "" end;

def section($heading; $checks):
    if ($checks | length) > 0
    then "\n### \($heading)\n\n| Test | Detail |\n|---|---|\n" + ($checks | map(row) | join("\n")) + "\n"
    else "" end;

(run_link(.id)) as $run_url
| ($ARGS.named.marker // "<!-- sharkqa-auto-tests -->") + "\n## SharkQA Auto Tests" + (($ARGS.named.name // "") | if . != "" then ": " + . else "" end) + "\n"
+ (if .pr_sha then "\nCommit \(.pr_sha[0:8] | safe)\n" else "" end)
+ (if $run_url != "" then "\n[View full run in SharkQA](\($run_url))\n" else "" end)
+ (if .status == "failed" then "\nThe run failed: \(.failure_reason // "unknown reason" | safe)\n"
   elif .status == "cancelled" then "\nThe run was cancelled.\n"
   else "" end)
+ (if .summary.sign_in_failed then "\n**The test account could not sign in on this preview.** Checks that need it said nothing about this change. \(.summary.sign_in_failed | safe)\n" else "" end)
+ (if .summary.preview_replaced then "\n**Another commit replaced this preview during the run, so this one was not verified.** What is listed here may be about the other commit.\n" else "" end)
+ (if .summary.preview_ended then "\n**GitHub marked this preview's deployment inactive during the run, so this is not verified.** Deploy the commit again.\n" else "" end)
+ (if .summary.preview_unconfirmed then "\n**GitHub did not confirm that this preview still showed the commit, so this is not verified.** Run the job again.\n" else "" end)
+ bug_section([.checks[] | select(.status == "bug" and (.dismissed // false | not))]; $run_url)
+ changes([.checks[] | select(.status == "update_proposed")])
+ section("New tests that fail without this change"; [.checks[] | select(.status == "kept" and .proves_change == true and (.replacement | not))])
+ section("New tests kept"; [.checks[] | select(.status == "kept" and .proves_change != true and (.replacement | not))])
+ section("Claims that could not be confirmed"; [.checks[] | select(.status == "discarded" and (.replacement | not))])
+ section("Flaky"; [.checks[] | select(.status == "flaky")])
+ section("Could not be checked"; [.checks[] | select(.status == "inconclusive")])
+ (
    [.checks[] | select(.status == "passed")] | length
    | if . > 0 then "\n\(.) kept test(s) still pass.\n" else "" end
  )
+ (
    [(.summary.rejected // [])[] | select(.covered | not)]
    | if length > 0
      then "\n### Planned tests that could not be run\n\n" + (map("- \(.title | safe): \(.reason | safe)") | join("\n")) + "\n"
      else "" end
  )
+ (
    (.summary.not_checkable // [])
    | if length > 0
      then "\n<details>\n<summary>\(length) item(s) not checkable in a browser</summary>\n\n" + (map("- \(.claim | safe): \(.reason | safe)") | join("\n")) + "\n\n</details>\n"
      else "" end
  )
