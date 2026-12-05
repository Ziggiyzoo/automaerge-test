#!/usr/bin/env bash
# Daily @mention: Dependabot PRs auto-merged in the window, plus PRs awaiting REVIEWER,
# across every App installation whose account is in OWNERS. Other installations are ignored:
# the App is public, so strangers can install it.
set -euo pipefail
: "${APP_ID:?}" "${APP_KEY:?}" "${OWNERS:?}" "${REVIEWER:?}" "${DIGEST_REPO:?}"
HOURS=${HOURS:-24} KEEP_DAYS=${KEEP_DAYS:-14}
. "$(dirname "$0")/semver.sh"
api=https://api.github.com
key=$(mktemp); trap 'rm -f "$key"' EXIT; chmod 600 "$key"; printf '%s\n' "$APP_KEY" >"$key"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
now=$(date +%s)
h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
p=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$APP_ID" | b64url)
jwt="$h.$p.$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$key" -binary | b64url)"
as_app() { curl -fsS -X "$1" -H "Authorization: Bearer $jwt" -H "Accept: application/vnd.github+json" "$api$2"; }

bot="$(as_app GET /app | jq -r .slug)[bot]"
since=$(date -u -d "-$HOURS hours" +%FT%TZ)
cutoff=$(date -u -d "-$KEEP_DAYS days" +%FT%TZ)
rows=$(mktemp) waiting=$(mktemp); trap 'rm -f "$key" "$rows" "$waiting"' EXIT
declare -A token

while read -r id login; do
  [[ " $OWNERS " == *" $login "* ]] || { echo "ignoring installation on $login (not in OWNERS)"; continue; }
  token[$login]=$(as_app POST "/app/installations/$id/access_tokens" | jq -r .token)
  export GH_TOKEN=${token[$login]}
  for repo in $(gh api --paginate /installation/repositories --jq '.repositories[].full_name'); do
    gh api "repos/$repo/pulls?state=closed&sort=updated&direction=desc&per_page=100" --jq \
      ".[] | select(.merged_at != null and .merged_at >= \"$since\" and any(.labels[]; .name == \"auto-merge\"))
           | {n: .number, url: .html_url, title, body: (.body // \"\")} | @base64" |
      while read -r pr; do
        j=$(base64 -d <<<"$pr"); n=$(jq -r .n <<<"$j"); url=$(jq -r .url <<<"$j"); link="[${repo#*/} #$n]($url)"
        # Single updates name the package in the title; grouped ones list "Updates `x` from a to b" in the body.
        ups=$(jq -r .title <<<"$j" | sed -nE '/ group /!s/.*[Bb]ump ([^ ]+) from ([^ ]+) to ([^ ]+).*/\1 \2 \3/p')
        [[ -n $ups ]] || ups=$(jq -r .body <<<"$j" | grep -oE 'Updates `[^`]+` from [^ ]+ to [^ ]+[0-9A-Za-z]' | tr -d '`' | awk '{ print $2, $4, $6 }' || true)
        if [[ -z $ups ]]; then printf '%s\t\t\t?\t%s\n' "$(jq -r .title <<<"$j")" "$link" >>"$rows"; continue; fi
        while read -r dep from to; do
          printf '`%s`\t%s\t%s\t%s\t%s\n' "$dep" "$from" "$to" "$(semver_type "$from" "$to")" "$link" >>"$rows"
        done <<<"$ups"
      done
    gh api "repos/$repo/pulls?state=open&per_page=100" --jq \
      ".[] | select((.draft | not) and any(.requested_reviewers[]; .login == \"$REVIEWER\"))
           | \"[\(.base.repo.name) #\(.number)](\(.html_url))\"" >>"$waiting"
  done
done < <(as_app GET "/app/installations?per_page=100" | jq -r '.[] | "\(.id) \(.account.login)"')

export GH_TOKEN=${token[${DIGEST_REPO%%/*}]:?"no allowlisted installation covers $DIGEST_REPO"}
gh api "repos/$DIGEST_REPO/labels" -f name=digest -f color=5319E7 >/dev/null 2>&1 || true
issue=$(gh api "repos/$DIGEST_REPO/issues?state=open&labels=digest&creator=$bot" --jq '.[0].number // empty')
[[ -n $issue ]] || issue=$(gh api "repos/$DIGEST_REPO/issues" -f title="Automatic merges" -f 'labels[]=digest' \
  -f body="Daily digest of Dependabot updates merged automatically. Comments older than $KEEP_DAYS days are deleted." --jq .number)

if [[ -s $rows || -s $waiting ]]; then
  {
    printf '@%s Automatic merges, %s\n\n' "$REVIEWER" "$(date -u '+%-d %b %Y')"
    if [[ -s $rows ]]; then
      printf '| Dependency | Version | Type | Repos |\n|---|---|---|---|\n'
      sort "$rows" | awk -F'\t' '{ k = $1 FS $2 FS $3 FS $4; if (k in r) r[k] = r[k] ", " $5; else { r[k] = $5; keys[++n] = k } }
        END { for (i = 1; i <= n; i++) { split(keys[i], f, FS); v = (f[2] == "") ? "" : f[2] " → " f[3]; printf "| %s | %s | %s | %s |\n", f[1], v, f[4], r[keys[i]] } }'
    else printf 'No automatic merges.\n'; fi
    [[ -s $waiting ]] && printf '\nWaiting on you: %s\n' "$(paste -sd, "$waiting" | sed 's/,/, /g')"
  } | gh api "repos/$DIGEST_REPO/issues/$issue/comments" -F body=@- --jq .html_url
else
  echo "nothing to report"
fi

gh api --paginate "repos/$DIGEST_REPO/issues/$issue/comments" \
  --jq ".[] | select(.user.login == \"$bot\" and .created_at < \"$cutoff\") | .id" |
  while read -r c; do gh api -X DELETE "repos/$DIGEST_REPO/issues/comments/$c"; echo "deleted comment $c"; done
