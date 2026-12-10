#!/usr/bin/env bash
# Deploy the commit of this run through Shipyard and mirror the result.
# Inputs arrive as SY_* environment variables (see action.yml).
set -euo pipefail

# Workflow commands have to reach the step's own output, also from inside $( ).
exec 3>&1

# fail MESSAGE [STATUS]: end the step with the reason, and hand the reason on:
# output `error`, and SHIPYARD_DEPLOY_ERROR for the later steps of the job
# (slack-notify shows it). One line, control characters taken out, so it
# cannot start a second NAME=VALUE line in $GITHUB_OUTPUT or $GITHUB_ENV.
fail() {
  local reason
  reason="$(printf '%s' "$1" | tr -d '\000-\037')"
  [ "${#reason}" -le 1000 ] || reason="${reason:0:997}..."
  echo "::error::$reason"
  { echo "status=${2:-failed}"; printf 'error=%s\n' "$reason"; } >> "$GITHUB_OUTPUT"
  [ -z "${GITHUB_ENV:-}" ] || printf 'SHIPYARD_DEPLOY_ERROR=%s\n' "$reason" >> "$GITHUB_ENV"
  exit 1
}

command -v curl >/dev/null || fail "curl is not installed on this runner"
command -v python3 >/dev/null || fail "python3 is not installed on this runner"

platform="${SY_PLATFORM_URL%/}"
[ -n "$platform" ] || fail "platform-url is empty. Pass the organisation variable: platform-url: \${{ vars.SHIPYARD_PLATFORM_URL }}"
audience="${SY_AUDIENCE:-}"
[ -n "$audience" ] || audience="$platform"
case "$SY_ENVIRONMENT" in staging|production) ;; *) fail "environment must be staging or production, got '$SY_ENVIRONMENT'" ;; esac
case "$SY_DRY_RUN" in true|false) ;; *) fail "dry-run must be true or false" ;; esac
[[ "$SY_TIMEOUT_MINUTES" =~ ^[0-9]+$ && "$SY_POLL_SECONDS" =~ ^[0-9]+$ && "$SY_POLL_SECONDS" -ge 2 ]] || fail "timeout-minutes and poll-seconds must be whole numbers (poll at least 2)"

if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
  fail "No identity token available. Add 'permissions: id-token: write' to the job that uses shipyard-deploy."
fi

curl_opts=(--silent --show-error --max-time 60)
[ -z "$SY_CA_CERT_FILE" ] || curl_opts+=(--cacert "$SY_CA_CERT_FILE")

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# json FILE KEY [DEFAULT] — one top-level value of a JSON file, as text.
json() {
  python3 - "$1" "$2" "${3:-}" <<'PY'
import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    v = None
if v is None:
    v = sys.argv[3]
print(v if isinstance(v, str) else json.dumps(v))
PY
}

# A fresh identity token for every call: they live about five minutes.
id_token() {
  curl "${curl_opts[@]}" --fail -H "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1], safe=""))' "$audience")" \
    > "$work/token.json" || return 1
  local t
  t="$(json "$work/token.json" value)"
  [ -n "$t" ] || return 1
  echo "::add-mask::$t" >&3
  printf '%s' "$t"
}

# call METHOD PATH [BODY_FILE] → HTTP status on stdout, body in $work/body.json
call() {
  local token code
  token="$(id_token)" || { echo "000"; return 0; }
  local args=("${curl_opts[@]}" -o "$work/body.json" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $token" -H 'Accept: application/json')
  [ -z "${3:-}" ] || args+=(-H 'Content-Type: application/json' --data-binary "@$3")
  code="$(curl "${args[@]}" "$platform$2" || true)"
  echo "${code:-000}"
}

python3 - "$SY_ENVIRONMENT" "$SY_APP" "$SY_DRY_RUN" > "$work/request.json" <<'PY'
import json, sys
body = {"environment": sys.argv[1], "dry_run": sys.argv[3] == "true"}
if sys.argv[2]:
    body["app"] = sys.argv[2]
print(json.dumps(body))
PY

echo "Asking Shipyard to deploy ${GITHUB_REPOSITORY}@${GITHUB_SHA:0:8} to ${SY_ENVIRONMENT}${SY_APP:+ (app ${SY_APP})}"
code="$(call POST /api/hooks/github/deploy "$work/request.json")"
if [ "$code" = "000" ]; then
  fail "Could not reach the Platform at $platform (or could not get an identity token). The job must run on the self-hosted deployment runner."
fi
if [ "$code" -lt 200 ] || [ "$code" -ge 300 ]; then
  fail "Shipyard refused the deploy (HTTP $code): $(json "$work/body.json" error "no reason given")" refused
fi

# A dry run is answered straight away with the plan; nothing is deployed.
if [ "$SY_DRY_RUN" = "true" ]; then
  echo "Dry run for $(json "$work/body.json" shipyard "this app"): nothing deployed."
  { echo "### Shipyard dry run: $(json "$work/body.json" shipyard)"; echo; echo '```json'; python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("result"), indent=2))' "$work/body.json"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
  echo "status=success" >> "$GITHUB_OUTPUT"
  exit 0
fi

run_id="$(json "$work/body.json" id)"
echo "run-id=$run_id" >> "$GITHUB_OUTPUT"
echo "Shipyard run $run_id accepted for $(json "$work/body.json" shipyard "this app")"

deadline=$(( $(date +%s) + SY_TIMEOUT_MINUTES * 60 ))
last="" misses=0 status="syncing"
while :; do
  code="$(call GET "/api/hooks/github/deploy/$run_id")"
  if [ "$code" = "200" ]; then
    misses=0
    status="$(json "$work/body.json" status)"
    line="$(python3 - "$work/body.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
jobs = " ".join(f"{j.get('name')}={j.get('status')}" for j in d.get("jobs") or [])
print(f"{d.get('status')}{' · ' + d['stage'] if d.get('stage') else ''}{' · ' + jobs if jobs else ''}")
PY
)"
    [ "$line" = "$last" ] || { echo "$(date -u +%H:%M:%S) $line"; last="$line"; }
    case "$status" in success|failed|canceled) break ;; esac
  else
    misses=$((misses + 1))
    echo "$(date -u +%H:%M:%S) status check answered HTTP $code (attempt $misses)"
    [ "$misses" -lt 12 ] || fail "Lost contact with the Platform while waiting for run $run_id. The deploy may still be running: check Shipyard."
  fi
  [ "$(date +%s)" -lt "$deadline" ] || { status="timeout"; break; }
  sleep "$SY_POLL_SECONDS"
done

deploy_url="$(json "$work/body.json" deploy_url)"
pipeline_url="$(json "$work/body.json" pipeline_url)"
echo "status=$status" >> "$GITHUB_OUTPUT"
echo "deploy-url=$deploy_url" >> "$GITHUB_OUTPUT"
echo "pipeline-url=$pipeline_url" >> "$GITHUB_OUTPUT"

# "Promote to production": only after a successful staging deploy. Platform
# sends promote_url when promotions are open for the app ("" or no key: no
# link). promote-url-base builds the link for another Platform (a test repo
# pointed at staging Platform). Only an https URL without spaces or Slack
# link characters is passed on.
promote_url=""
if [ "$status" = "success" ] && [ "$SY_ENVIRONMENT" = "staging" ]; then
  promote_url="$(python3 - "$work/body.json" "${SY_PROMOTE_URL_BASE:-}" "${GITHUB_REPOSITORY:-}" "${GITHUB_SHA:-}" <<'PY'
import json, re, sys, urllib.parse
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
base, repo, sha = sys.argv[2].strip().rstrip("/"), sys.argv[3], sys.argv[4]
url = ""
if base:
    q = {"repo": repo, "sha": sha}
    if d.get("shipyard"):
        q["app"] = d["shipyard"]
    url = base + "/promote?" + urllib.parse.urlencode(q)
elif isinstance(d.get("promote_url"), str):
    url = d["promote_url"]
print(url if re.fullmatch(r"https://[^\s<>|\"']+", url or "") else "")
PY
)"
fi
echo "promote-url=$promote_url" >> "$GITHUB_OUTPUT"
[ -z "${GITHUB_ENV:-}" ] || printf 'SHIPYARD_PROMOTE_URL=%s\n' "$promote_url" >> "$GITHUB_ENV"

{
  echo "### Shipyard deploy: $status"
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| App | $(json "$work/body.json" shipyard "$SY_APP") |"
  echo "| Environment | $SY_ENVIRONMENT |"
  echo "| Commit | \`${GITHUB_SHA:0:8}\` |"
  [ -z "$deploy_url" ] || echo "| Site | $deploy_url |"
  [ -z "$pipeline_url" ] || echo "| Shipyard pipeline | $pipeline_url |"
  python3 - "$work/body.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
jobs = d.get("jobs") or []
if jobs:
    print("\n| Job | Result |\n|---|---|")
    for j in jobs:
        print(f"| {j.get('name')} | {j.get('status')} |")
if d.get("error"):
    print(f"\n**Reason:** {d['error']}")
if d.get("log_tail"):
    print("\n<details><summary>Last lines of the failed job</summary>\n\n```\n" + d["log_tail"] + "\n```\n</details>")
PY
  if [ -n "$promote_url" ]; then
    echo
    echo "### Promote to production"
    echo
    echo "**[Promote to production]($promote_url)** opens Platform for exactly this commit: what production would get (pinned files only), the production gate, freezes, and who approves."
  fi
} >> "$GITHUB_STEP_SUMMARY"

# Shipyard's changes that GitHub lacks (Platform item 142): a plain sentence,
# the app's backflow pull request and its read-only Platform page. Shown on
# success and failure alike, in the log, the run summary, and handed on to
# slack-notify (SHIPYARD_NOTICE, SHIPYARD_BACKFLOW_URL, SHIPYARD_BACKFLOW_PAGE_URL).
# One line each, control characters taken out; only https URLs without
# spaces or Slack link characters are passed on.
python3 - "$work/body.json" > "$work/notice.env" <<'PY'
import json, re, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
def url(v):
    return v if isinstance(v, str) and re.fullmatch(r"https://[^\s<>|\"']+", v) else ""
def line(v, n):
    v = v if isinstance(v, str) else ""
    v = re.sub(r"[\x00-\x1f\x7f]", " ", v).replace("${{", "$ {{").strip()
    return v if len(v) <= n else v[: n - 3] + "..."
print("notice=" + line(d.get("notice"), 700))
print("backflow-url=" + url(d.get("backflow_url")))
print("backflow-page-url=" + url(d.get("backflow_page_url")))
PY
notice="$(sed -n 's/^notice=//p' "$work/notice.env")"
backflow_url="$(sed -n 's/^backflow-url=//p' "$work/notice.env")"
backflow_page_url="$(sed -n 's/^backflow-page-url=//p' "$work/notice.env")"
cat "$work/notice.env" >> "$GITHUB_OUTPUT"
if [ -n "${GITHUB_ENV:-}" ]; then
  printf 'SHIPYARD_NOTICE=%s\nSHIPYARD_BACKFLOW_URL=%s\nSHIPYARD_BACKFLOW_PAGE_URL=%s\n' "$notice" "$backflow_url" "$backflow_page_url" >> "$GITHUB_ENV"
fi
if [ -n "$notice" ]; then
  echo "::notice title=Shipyard changes for GitHub::$notice"
fi
if [ -n "$notice" ] || [ -n "$backflow_url" ]; then
  {
    echo
    echo "### Shipyard changes for GitHub"
    echo
    [ -z "$notice" ] || echo "$notice"
    echo
    [ -z "$backflow_url" ] || echo "- **[Pull request with Shipyard's changes]($backflow_url)**: merge it, or re-apply the lines you want in your own branch."
    [ -z "$backflow_page_url" ] || echo "- [What Shipyard changed, on Platform]($backflow_page_url) (read-only)"
  } >> "$GITHUB_STEP_SUMMARY"
fi

case "$status" in
  success) echo "Deployed.${deploy_url:+ $deploy_url}" ;;
  timeout) fail "Still running after ${SY_TIMEOUT_MINUTES} minutes (run $run_id). It was not cancelled: check Shipyard." timeout ;;
  *)
    tail_text="$(json "$work/body.json" log_tail)"
    [ -z "$tail_text" ] || { echo "::group::Last lines of the failed job"; printf '%s\n' "$tail_text"; echo "::endgroup::"; }
    fail "Shipyard deploy $status: $(json "$work/body.json" error "see the job list above")" "$status"
    ;;
esac
