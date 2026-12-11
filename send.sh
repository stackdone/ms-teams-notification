#!/usr/bin/env bash
# shellcheck disable=SC2016  # $vars inside single-quoted strings are jq variables, not shell
set -euo pipefail

WEBHOOK="${WEBHOOK:-}"
if [ -z "$WEBHOOK" ]; then
  echo "::error::webhook-url is empty. Set the Teams Workflows webhook URL (usually via a repo/org secret, e.g. secrets.TEAMS_WEBHOOK_URL). Note: secrets are not available to pull_request runs from forks."
  exit 1
fi
echo "::add-mask::$WEBHOOK"

API="${GITHUB_API_URL:-https://api.github.com}"
SERVER="${GITHUB_SERVER_URL:-https://github.com}"

# Fail with a readable message instead of "command not found" mid-card.
for bin in curl jq python3; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "::error::$bin is required; GitHub-hosted runners ship it, self-hosted ones may not"
    exit 1
  fi
done

# Optional inputs. action.yml always exports them, so these defaults only
# matter when it drifts out of sync with this script (a missing env: line) or
# a value arrives empty: degrade, don't die on "unbound variable" / jq.
GH_TOKEN="${GH_TOKEN:-}"
MAX_FILES="${MAX_FILES:-5}"
MAX_JOBS="${MAX_JOBS:-5}"
case "$MAX_FILES" in '' | *[!0-9]*) MAX_FILES=5 ;; esac
case "$MAX_JOBS" in '' | *[!0-9]*) MAX_JOBS=5 ;; esac

# Shared curl options: bounded, retried (429/5xx honour Retry-After).
CURL=(curl --silent --show-error --connect-timeout 10 --max-time 30
  --retry 2 --retry-delay 1 --retry-all-errors)

# fetch <url>: GET a GitHub API resource. Never aborts the notification — a
# broken token, a rate limit or a proxy HTML page degrades to "{}" with a
# ::warning:: instead of a card that silently loses half its sections.
fetch() {
  local url="$1" body
  if ! body=$("${CURL[@]}" -H "Authorization: Bearer $GH_TOKEN" \
    -H "Accept: application/vnd.github+json" "$url"); then
    echo "::warning::GitHub API request failed: $url" >&2
    printf '{}'
    return 0
  fi
  if ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$body"; then
    echo "::warning::GitHub API returned a non-JSON response: $url" >&2
    printf '{}'
    return 0
  fi
  if jq -e '(.message? | type) == "string"' >/dev/null 2>&1 <<<"$body"; then
    echo "::warning::GitHub API error: $(jq -r '.message' <<<"$body") ($url)" >&2
    printf '{}'
    return 0
  fi
  printf '%s' "$body"
}

# fetch_jobs: the jobs endpoint returns 100 per page; a big matrix easily
# exceeds that, so walk the pages (capped, we only ever render a handful).
fetch_jobs() {
  local page=1 body count acc=""
  while [ "$page" -le 10 ]; do
    body=$(fetch "$API/repos/$REPO/actions/runs/$RUN_ID/jobs?per_page=100&page=$page")
    count=$(jq -r '[(.jobs // [])[] | select(.status == "completed")] | length' <<<"$body")
    acc="$acc$body"$'\n'
    if [ "$count" -lt 100 ]; then
      break
    fi
    page=$((page + 1))
  done
  jq -s '{jobs: (map(.jobs // []) | add // [])}' <<<"$acc"
}

# md escapes Adaptive Card markdown. Commit messages, file names and job names
# are attacker-controlled on fork PRs: unescaped "[x](https://evil)" in a
# commit message renders as a clickable link in the channel.
JQ_MD='def md: tostring | gsub("(?<c>[\\\\`*_\\[\\]<~|#])"; "\\\(.c)");'

if [ "$STATUS" = "success" ]; then
  COLOR="Good"; TITLE="✅ ${APP_NAME} build succeeded"
elif [ "$STATUS" = "cancelled" ]; then
  COLOR="Warning"; TITLE="⚠️ ${APP_NAME} build cancelled"
elif [ "$STATUS" = "skipped" ]; then
  COLOR="Default"; TITLE="⏭️ ${APP_NAME} build skipped"
elif [ "$STATUS" = "timed_out" ]; then
  COLOR="Attention"; TITLE="⏱️ ${APP_NAME} build timed out"
elif [ "$STATUS" = "action_required" ]; then
  COLOR="Warning"; TITLE="🔔 ${APP_NAME} build needs action"
elif [ "$STATUS" = "startup_failure" ]; then
  COLOR="Attention"; TITLE="❌ ${APP_NAME} build failed to start"
else
  COLOR="Attention"; TITLE="❌ ${APP_NAME} build ${STATUS}"
fi

COMMIT_MESSAGE=""
FILES_LIST=""
FILES_MORE=""
FILES_MORE_COUNT=0
if [ -n "$GH_TOKEN" ]; then
  COMMIT_JSON=$(fetch "$API/repos/$REPO/commits/$SHA")
  COMMIT_MESSAGE=$(jq -r '.commit.message // ""' <<<"$COMMIT_JSON")
  FILE_COUNT=$(jq -r '(.files // []) | length' <<<"$COMMIT_JSON")
  # each filename links to its blob at this commit; path segments are
  # percent-encoded individually so '/' stays a separator, not %2F
  JQ_FILELINKS='def filelinks($base): map("• [" + (. | md) + "](" + $base + ((. / "/") | map(@uri) | join("/")) + ")") | join("\n");'
  FILES_LIST=$(jq -r --arg base "$SERVER/$REPO/blob/$SHA/" --argjson max "$MAX_FILES" "
    $JQ_MD
    $JQ_FILELINKS
    [(.files // [])[].filename][:\$max] | filelinks(\$base)
  " <<<"$COMMIT_JSON")
  if [ "$FILE_COUNT" -gt "$MAX_FILES" ]; then
    # the rest goes into a collapsed block the reader can expand in Teams
    FILES_MORE=$(jq -r --arg base "$SERVER/$REPO/blob/$SHA/" --argjson max "$MAX_FILES" "
      $JQ_MD
      $JQ_FILELINKS
      [(.files // [])[].filename][\$max:] | filelinks(\$base)
    " <<<"$COMMIT_JSON")
    FILES_MORE_COUNT=$((FILE_COUNT - MAX_FILES))
  fi
fi

# fmtdur turns seconds into "1h 2m 3s" (leading zero units dropped)
JQ_FMTDUR='def fmtdur: floor
  | (. / 3600 | floor) as $h | (. % 3600 / 60 | floor) as $m | (. % 60) as $s
  | (if $h > 0 then "\($h)h " else "" end)
  + (if $h > 0 or $m > 0 then "\($m)m " else "" end)
  + "\($s)s";'

WORKFLOW_FACT=""
JOBS_LIST=""
JOBS_MORE=""
JOBS_MORE_COUNT=0
if [ -n "$GH_TOKEN" ] && [ -n "${RUN_ID:-}" ]; then
  RUN_JSON=$(fetch "$API/repos/$REPO/actions/runs/$RUN_ID")

  # "[<workflow> #<run_number>](run url) — took 1m 30s".
  # For a finished run the duration ends at updated_at, not at "now": the
  # notifier may run minutes after the build finished (workflow_run, re-run).
  WORKFLOW_FACT=$(jq -r --arg name "${WORKFLOW_NAME:-}" --arg url "$RUN_URL" "
    $JQ_FMTDUR
    $JQ_MD
    if .run_number then
      ((if \$name == \"\" then (.name // \"workflow\") else \$name end) | md) as \$wf
      | (.run_started_at // .created_at) as \$t
      | (if \$t == null then null
         elif .status == \"completed\" then ((.updated_at // \$t) | fromdateiso8601) - (\$t | fromdateiso8601)
         else now - (\$t | fromdateiso8601) end) as \$secs
      | \"[\\(\$wf) #\\(.run_number)](\(\$url))\"
        + (if \$secs == null then \"\" else \" — took \\(\$secs | fmtdur)\" end)
    else \"\" end
  " <<<"$RUN_JSON")

  # auto-detect the PR when not passed explicitly
  if [ -z "${PR_NUMBER:-}" ]; then
    PR_NUMBER=$(jq -r '(.pull_requests // [])[0].number // ""' <<<"$RUN_JSON")
  fi

  # pull_request runs get a synthetic "N/merge" ref — show the real source branch instead
  case "${REF_NAME:-}" in
    */merge)
      HEAD_REF=$(jq -r '(.pull_requests // [])[0].head.ref // .head_branch // ""' <<<"$RUN_JSON")
      if [ -n "$HEAD_REF" ]; then
        REF_NAME="$HEAD_REF"
        REF_URL="$SERVER/$REPO/tree/$(jq -rn --arg r "$HEAD_REF" '$r | split("/") | map(@uri) | join("/")')"
      fi
      ;;
  esac

  # per-job status + duration, e.g. "✓ [build](url) — 1m 12s"
  if [ "${INCLUDE_JOBS:-true}" = "true" ] || { [ "${INCLUDE_JOBS:-true}" = "on-failure" ] && [ "$STATUS" != "success" ]; }; then
    JOBS_JSON=$(fetch_jobs)
    JQ_JOBLINES="$JQ_FMTDUR
      $JQ_MD
      def joblines: [(.jobs // [])[] | select(.status == \"completed\")
        | (if .conclusion == \"success\" then \"✓\"
           elif .conclusion == \"failure\" then \"✗\"
           else \"»\" end) as \$icon
        | \"\\(\$icon) [\\(.name | md)](\\(.html_url))\"
          + (if .started_at and .completed_at then
               \" — \\((.completed_at | fromdateiso8601) - (.started_at | fromdateiso8601) | fmtdur)\"
             else \"\" end)
      ];"
    JOBS_LIST=$(jq -r --argjson max "$MAX_JOBS" "
      $JQ_JOBLINES joblines[:\$max] | join(\"\n\")
    " <<<"$JOBS_JSON")
    JOBS_TOTAL=$(jq -r '[(.jobs // [])[] | select(.status == "completed")] | length' <<<"$JOBS_JSON")
    if [ "$JOBS_TOTAL" -gt "$MAX_JOBS" ]; then
      # the rest goes into a collapsed block the reader can expand in Teams
      JOBS_MORE=$(jq -r --argjson max "$MAX_JOBS" "
        $JQ_JOBLINES joblines[\$max:] | join(\"\n\")
      " <<<"$JOBS_JSON")
      JOBS_MORE_COUNT=$((JOBS_TOTAL - MAX_JOBS))
    fi
  fi
fi

PR_URL=""
if [ -n "${PR_NUMBER:-}" ]; then
  PR_URL="$SERVER/$REPO/pull/$PR_NUMBER"
fi

STATUS_UPPER=$(echo "$STATUS" | tr '[:lower:]' '[:upper:]')
SENT_AT=$(LC_ALL=C date -u +"%A, %d %B %Y, %H:%M UTC")

PAYLOAD_FILE="${RUNNER_TEMP:-/tmp}/teams-payload.json"

jq -n \
  --arg title "$TITLE" --arg color "$COLOR" \
  --arg ref "${REF_NAME:-}" --arg event "${EVENT_NAME:-}" --arg actor "${ACTOR:-}" \
  --arg status "$STATUS_UPPER" --arg sentAt "$SENT_AT" \
  --arg refUrl "${REF_URL:-}" \
  --arg repo "$REPO" --arg repoUrl "$SERVER/$REPO" \
  --arg message "$COMMIT_MESSAGE" --arg files "$FILES_LIST" \
  --arg runUrl "$RUN_URL" --arg commitUrl "$COMMIT_URL" \
  --arg prUrl "$PR_URL" \
  --arg workflow "$WORKFLOW_FACT" --arg jobs "$JOBS_LIST" \
  --arg filesMore "$FILES_MORE" --arg moreCount "$FILES_MORE_COUNT" \
  --arg jobsMore "$JOBS_MORE" --arg jobsMoreCount "$JOBS_MORE_COUNT" \
  'def md: tostring | gsub("(?<c>[\\\\`*_\\[\\]<~|#])"; "\\\(.c)");
  {
    type: "message",
    attachments: [{
      contentType: "application/vnd.microsoft.card.adaptive",
      content: {
        "$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
        type: "AdaptiveCard",
        version: "1.4",
        body: (
          [
            { type: "TextBlock", size: "Medium", weight: "Bolder", color: $color, text: ($title | md) },
            { type: "FactSet", facts: (
              [
                { title: "Repository", value: "[\($repo | md)](\($repoUrl))" },
                { title: "Branch", value: "[\($ref | md)](\($refUrl))" }
              ]
              + (if $workflow == "" then [] else [{ title: "Workflow", value: $workflow }] end)
              + [
                { title: "Event",  value: ($event | md) },
                { title: "Status", value: ($status | md) },
                { title: "Actor",  value: ($actor | md) },
                { title: "Date",   value: $sentAt }
              ]
            )}
          ]
          + (if $jobs == "" then [] else [
              { type: "TextBlock", weight: "Bolder", text: "Jobs", spacing: "Medium" },
              { type: "TextBlock", text: $jobs, wrap: true, isSubtle: true }
            ] end)
          + (if $jobsMore == "" then [] else [
              { type: "TextBlock", id: "moreJobs", text: $jobsMore,
                wrap: true, isSubtle: true, isVisible: false, spacing: "None" },
              { type: "ColumnSet", id: "moreJobsToggle", spacing: "None",
                selectAction: { type: "Action.ToggleVisibility",
                                targetElements: ["moreJobs", "moreJobsToggle"] },
                columns: [
                  { type: "Column", width: "auto", items: [
                    { type: "TextBlock", text: "…and", isSubtle: true } ] },
                  { type: "Column", width: "stretch", spacing: "Small", items: [
                    { type: "TextBlock", text: "\($jobsMoreCount) more", color: "Accent" } ] }
                ] }
            ] end)
          + (if $message == "" then [] else [
              { type: "TextBlock", weight: "Bolder", text: "Commit message", spacing: "Medium" },
              { type: "TextBlock", text: ($message | md), wrap: true, isSubtle: true }
            ] end)
          + (if $files == "" then [] else [
              { type: "TextBlock", weight: "Bolder", text: "Files changed", spacing: "Medium" },
              { type: "TextBlock", text: $files, wrap: true, isSubtle: true }
            ] end)
          + (if $filesMore == "" then [] else [
              { type: "TextBlock", id: "moreFiles", text: $filesMore,
                wrap: true, isSubtle: true, isVisible: false, spacing: "None" },
              { type: "ColumnSet", id: "moreFilesToggle", spacing: "None",
                selectAction: { type: "Action.ToggleVisibility",
                                targetElements: ["moreFiles", "moreFilesToggle"] },
                columns: [
                  { type: "Column", width: "auto", items: [
                    { type: "TextBlock", text: "• …and", isSubtle: true } ] },
                  { type: "Column", width: "stretch", spacing: "Small", items: [
                    { type: "TextBlock", text: "\($moreCount) more", color: "Accent" } ] }
                ] }
            ] end)
        ),
        actions: (
          [
            { type: "Action.OpenUrl", title: "View run",    url: $runUrl },
            { type: "Action.OpenUrl", title: "View commit", url: $commitUrl }
          ]
          + (if $prUrl == "" then [] else [{ type: "Action.OpenUrl", title: "View PR", url: $prUrl }] end)
        )
      }
    }]
  }' >"$PAYLOAD_FILE"

python3 - "$PAYLOAD_FILE" <<'PY_LIMIT'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
payload = json.loads(path.read_text(encoding="utf-8"))
card = payload["attachments"][0]["content"]
body = card["body"]
limit = 24000
removed_files = removed_jobs = 0
commit_trimmed = False
notice = None


def encode():
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def section_text(title):
    for i, item in enumerate(body[:-1]):
        if item.get("type") == "TextBlock" and item.get("text") == title:
            following = body[i + 1]
            if following.get("type") == "TextBlock":
                return following
    return None


def hidden(block_id):
    return next((b for b in body if b.get("id") == block_id), None)


def refresh_toggle(block_id):
    item = hidden(block_id)
    toggle = hidden(block_id + "Toggle")
    if not item or not item.get("text"):
        body[:] = [b for b in body if b.get("id") not in (block_id, block_id + "Toggle")]
    elif toggle:
        toggle["columns"][1]["items"][0]["text"] = str(len(item["text"].splitlines())) + " more"


def drop_line(item, index=-1):
    lines = item.get("text", "").splitlines()
    if not lines:
        return False
    lines.pop(index)
    item["text"] = "\n".join(lines)
    return True


def prune_section(title):
    """Drop a section header whose body was trimmed to nothing."""
    for i, item in enumerate(body):
        if item.get("type") == "TextBlock" and item.get("text") == title:
            if (i + 1 < len(body)
                    and body[i + 1].get("type") == "TextBlock"
                    and not (body[i + 1].get("text") or "").strip()):
                del body[i + 1]
                del body[i]
            return


def update_notice():
    global notice
    if notice is None:
        notice = {"type": "TextBlock", "wrap": True, "isSubtle": True}
        body.append(notice)
    parts = []
    if removed_files:
        parts.append(f"{removed_files} files omitted")
    if commit_trimmed:
        parts.append("Commit message shortened")
    if removed_jobs:
        parts.append(f"{removed_jobs} jobs omitted — View run")
    notice["text"] = "; ".join(parts)


original_bytes = len(encode())
while len(encode()) > limit:
    more_files = hidden("moreFiles")
    files = section_text("Files changed")
    message = section_text("Commit message")
    if more_files and drop_line(more_files):
        removed_files += 1
        refresh_toggle("moreFiles")
    elif files and drop_line(files):
        removed_files += 1
    elif message and message.get("text"):
        # Slice Unicode text, never serialized JSON or individual UTF-8 bytes.
        message["text"] = message["text"][:-256]
        commit_trimmed = True
    else:
        # Remove successful jobs first, retaining failures as long as possible.
        candidates = [b for b in (hidden("moreJobs"), section_text("Jobs"))
                      if b and b.get("text")]
        if not candidates:
            raise SystemExit("Teams payload exceeds 24000 bytes even after trimming; request not sent")
        chosen = None
        for item in candidates:
            lines = item["text"].splitlines()
            indices = [i for i, line in enumerate(lines) if line.startswith("✓")]
            if indices:
                chosen = (item, indices[-1])
                break
        item, index = chosen if chosen else (candidates[0], -1)
        drop_line(item, index)
        removed_jobs += 1
        refresh_toggle("moreJobs")
    update_notice()

# Empty section headers ("Files changed" with nothing under it) look like a
# rendering bug — drop them once their content is gone.
for _title in ("Jobs", "Commit message", "Files changed"):
    prune_section(_title)

encoded = encode()
path.write_bytes(encoded)
print(f"Teams payload: {original_bytes} -> {len(encoded)} bytes (budget {limit})")
if notice:
    print("::warning::Teams card shortened: " + notice["text"])
PY_LIMIT

RESPONSE_FILE="${RUNNER_TEMP:-/tmp}/teams-response.txt"
if ! HTTP_CODE=$("${CURL[@]}" -o "$RESPONSE_FILE" -w "%{http_code}" -X POST \
  -H "Content-Type: application/json" -d @"$PAYLOAD_FILE" "$WEBHOOK"); then
  echo "::error::Could not reach the Teams webhook (network error after retries)"
  exit 1
fi
case "$HTTP_CODE" in
  '' | *[!0-9]*) HTTP_CODE=000 ;;
esac

echo "Teams webhook responded with HTTP $HTTP_CODE"
if [ "$HTTP_CODE" -lt 200 ] || [ "$HTTP_CODE" -ge 300 ]; then
  echo "::error::MS Teams webhook returned HTTP $HTTP_CODE"
  exit 1
fi