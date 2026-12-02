#!/usr/bin/env bash
# audit.sh — fail-closed coverage audit over a directory of git repos.
# exit 0 = clean; exit 1 = gaps found (regenerated in <dir>/BACKUP.gaps)
# usage: bash audit.sh /path/to/repos-dir [--json]
#   --json : machine-readable JSON to stdout (root/gapCount/gaps[]); human line still to BACKUP.gaps
#            for cron/CI consumers that want structured results without parsing text
set -uo pipefail
JSON=0
ARGS=()
for a in "$@"; do
  if [ "$a" = "--json" ]; then JSON=1; else ARGS+=("$a"); fi
done
[ ${#ARGS[@]} -gt 0 ] || { echo "usage: audit.sh /path/to/repos-dir [--json]" >&2; exit 2; }
ROOT="${ARGS[0]}"
OUT="$ROOT/BACKUP.gaps"
: > "$OUT"
NOW=$(date +%s)
GAPS=0
JSON_GAPS=""
gap() { # gap TYPE REPO [DETAIL]
  echo "$1 $2${3:+ ($3)}" >> "$OUT"
  GAPS=$((GAPS+1))
  local jd=""
  if [ -n "${3:-}" ]; then
    jd=${3//\\/\\\\}; jd=${jd//\"/\\\"}
    jd=",\"detail\":\"$jd\""
  fi
  JSON_GAPS="${JSON_GAPS:+$JSON_GAPS,}{\"type\":\"$1\",\"repo\":\"$2\"$jd}"
}
# portable ISO8601 -> epoch (GNU date -d / BSD date -j -f / python3 fallback)
iso_to_epoch() {
  if date -u -d "$1" +%s >/dev/null 2>&1; then
    date -u -d "$1" +%s
  elif date -j -u -f "%Y-%m-%dT%H:%M:%S" "${1%%.*}" +%s >/dev/null 2>&1; then
    date -j -u -f "%Y-%m-%dT%H:%M:%S" "${1%%.*}" +%s
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c "import datetime,sys;print(int(datetime.datetime.fromisoformat(sys.argv[1].replace('Z','+00:00')).timestamp()))" "$1" 2>/dev/null || echo 0
  else
    echo 0
  fi
}
# portable repo discovery: BSD find lacks -printf/-print0 on -type d negation,
# so walk with a depth-limited glob-style loop and emit NUL-separated repo roots.
# ROOT/BACKUP.audit-ignore (one path per line, relative to ROOT, '#' comments ok)
# excludes repos that are not backup targets (e.g. tool/product repos living in
# the same directory) — intended repos are always skipped, fail-closed semantics
# unchanged for everything else.
IGNORE_FILE="$ROOT/BACKUP.audit-ignore"
ignore_check() { # returns 0 if $1 (absolute repo path) should be skipped
  [ -f "$IGNORE_FILE" ] || return 1
  local rel="${1#"$ROOT"/}"
  local line
  while IFS= read -r line; do
    line=${line%%\#*}; line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    [ "$rel" = "$line" ] && return 0
    [ "$rel" = "$line/" ] && return 0
  done < "$IGNORE_FILE"
  return 1
}
list_repos() {
  if find "$ROOT" -maxdepth 0 >/dev/null 2>&1 && find /dev/null -printf '' >/dev/null 2>&1; then
    # .git may be a dir (normal repo) or a file (linked worktree / submodule)
    find "$ROOT" -maxdepth 3 \( -name .git -type d -o -name .git -type f \) -printf '%h\0' 2>/dev/null
  else
    # portable fallback (BSD/macOS find): walk the tree, emit NUL-separated repo roots
    python3 - "$ROOT" <<'PYEOF'
import os, sys
root = sys.argv[1]
out = []
for dirpath, dirnames, filenames in os.walk(root):
    if dirpath != root and ('.git' in dirnames or '.git' in filenames):
        out.append(dirpath)
    dirnames[:] = [d for d in dirnames if d != '.git']
for p in out:
    sys.stdout.write(p + '\0')
PYEOF
  fi
}
# manifest-only checks shared by every code path (uncommitted changes, verified date)
manifest_checks() { # $1 = repo path
  if [ -n "$(git -C "$1" status --porcelain 2>/dev/null)" ]; then
    gap UNCOMMITTED-CHANGES "$1"
  fi
  local LV=$(sed -n 's/^last_verified:[[:space:]]*//p' "$1/BACKUP.manifest.yml" 2>/dev/null | head -1)
  LV=${LV%\"}; LV=${LV#\"}; LV=${LV%\'}; LV=${LV#\'}
  LV=${LV:-never}
  if [ "$LV" = "never" ]; then
    gap NEVER-VERIFIED "$1"
  else
    local LV_EPOCH=$(iso_to_epoch "$LV")
    if [ "$LV_EPOCH" -le 0 ]; then
      gap UNPARSEABLE-VERIFIED "$1" "last=$LV"
    else
      local CAD=$(sed -n 's/^cadence:[[:space:]]*//p' "$1/BACKUP.manifest.yml" 2>/dev/null | head -1)
      CAD=${CAD%\"}; CAD=${CAD%\'}; CAD=${CAD%\"}; CAD=${CAD#\'}
      # Honor the manifest-declared cadence instead of a hardcoded window.
      #   daily      -> LV must be < 1 day old
      #   weekly (or unset/unknown) -> < 7 days old (documented default)
      #   per-commit -> any commit newer than LV is unverified, regardless of age
      #                (also bound LV to 1 day so a commitless repo still cycles)
      local LIMIT=$((7*86400))
      case "$CAD" in
        daily) LIMIT=86400 ;;
        per-commit)
          LIMIT=86400
          local LAST_COMMIT_EPOCH=$(git -C "$1" log -1 --format=%ct 2>/dev/null || echo 0)
          if [ "$LAST_COMMIT_EPOCH" -gt 0 ] && [ "$LAST_COMMIT_EPOCH" -gt "$LV_EPOCH" ]; then
            gap UNVERIFIED-COMMIT "$1" "last=$LV last_commit=$(date -u -d "@$LAST_COMMIT_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$LAST_COMMIT_EPOCH")"
          fi
          ;;
      esac
      if [ $((NOW - LV_EPOCH)) -gt "$LIMIT" ]; then
        gap STALE-VERIFIED "$1" "last=$LV cadence=${CAD:-unset}"
      fi
    fi
  fi
}
while IFS= read -r -d '' repo; do
  if ignore_check "$repo"; then continue; fi
  if [ ! -f "$repo/BACKUP.manifest.yml" ]; then
    gap NO-MANIFEST "$repo"; continue
  fi
  BRANCH=$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")
  HEAD_SHA=$(git -C "$repo" rev-parse HEAD 2>/dev/null || echo "?")
  # verify against the manifest-declared remote (the intended backup target),
  # not the current origin — after a remote drift the origin check would pass
  # while the declared backup destination silently goes stale.
  # detached HEAD has no branch ref: ls-remote would silently return nothing
  # and be misreported as NO-REMOTE-STATE; call it out as its own gap instead.
  if ! git -C "$repo" symbolic-ref -q HEAD >/dev/null 2>&1; then
    gap DETACHED-HEAD "$repo" "head=${HEAD_SHA:0:7}"
    manifest_checks "$repo"
    continue
  fi
  M_REMOTE=$(sed -n 's/^remote:[[:space:]]*//p' "$repo/BACKUP.manifest.yml" 2>/dev/null | head -1)
  M_REMOTE=${M_REMOTE%\"}; M_REMOTE=${M_REMOTE#\"}; M_REMOTE=${M_REMOTE%\'}; M_REMOTE=${M_REMOTE#\'}
  A_REMOTE=$(git -C "$repo" remote get-url origin 2>/dev/null || echo "")
  VERIFY_URL=${M_REMOTE:-$A_REMOTE}
  # bounded network call: a hung ls-remote must not wedge the audit in cron/CI;
  # stderr is captured so transport/auth failures are reported as
  # REMOTE-UNREACHABLE rather than being masked as NO-REMOTE-STATE.
  LS_ERR=""
  if [ -z "$VERIFY_URL" ]; then
    REMOTE_SHA=""
  elif command -v timeout >/dev/null 2>&1; then
    REMOTE_SHA=$(timeout 30 git ls-remote "$VERIFY_URL" -h "refs/heads/$BRANCH" 2>"$ROOT/.audit-ls-remote.err" | cut -f1)
  else
    REMOTE_SHA=$(git ls-remote "$VERIFY_URL" -h "refs/heads/$BRANCH" 2>"$ROOT/.audit-ls-remote.err" | cut -f1)
  fi
  LS_RC=$?
  if [ $LS_RC -ne 0 ] || { [ -z "$REMOTE_SHA" ] && [ -s "$ROOT/.audit-ls-remote.err" ]; }; then
    LS_ERR=$(head -c 200 "$ROOT/.audit-ls-remote.err" 2>/dev/null | tr '\n' ' ')
    gap REMOTE-UNREACHABLE "$repo" "url=$VERIFY_URL ${LS_ERR:+err=$LS_ERR}"
    rm -f "$ROOT/.audit-ls-remote.err"
    manifest_checks "$repo"
    continue
  fi
  rm -f "$ROOT/.audit-ls-remote.err"
  if [ -z "$REMOTE_SHA" ]; then
    gap NO-REMOTE-STATE "$repo" "branch=$BRANCH"
  elif [ "$REMOTE_SHA" != "$HEAD_SHA" ]; then
    gap UNPUSHED "$repo" "head=${HEAD_SHA:0:7} remote=${REMOTE_SHA:0:7}"
  fi
  # UNPUSHED-BRANCH: commits on local branches other than the current one that
  # the remote does not have. The HEAD check above only proves the *current*
  # branch is backed; work merged onto a side branch (fix/feature) is invisible
  # to it and silently unbacked until a checkout makes it current.
  while IFS= read -r sb; do
    [ "$sb" = "$BRANCH" ] && continue
    [ "$sb" = "HEAD" ] && continue
    LOCAL_SHA=$(git -C "$repo" rev-parse "refs/heads/$sb" 2>/dev/null || echo "")
    [ -n "$LOCAL_SHA" ] || continue
    RS_ERR=""
    if command -v timeout >/dev/null 2>&1; then
      RS_SHA=$(timeout 30 git -C "$repo" ls-remote "$VERIFY_URL" -h "refs/heads/$sb" 2>"$ROOT/.audit-ls-remote.err" | cut -f1)
    else
      RS_SHA=$(git -C "$repo" ls-remote "$VERIFY_URL" -h "refs/heads/$sb" 2>"$ROOT/.audit-ls-remote.err" | cut -f1)
    fi
    RS_RC=$?
    # a side-branch probe that fails to REACH the remote (transport/auth error or
    # timeout) must not be misreported as "branch not on remote" — that would
    # send the user pushing a branch that already exists while the real cause
    # (network outage, expired credentials) stays hidden. Report it as
    # REMOTE-UNREACHABLE, same semantics as the current-branch check above.
    if [ $RS_RC -ne 0 ] && [ -s "$ROOT/.audit-ls-remote.err" ]; then
      RS_ERR=$(head -c 200 "$ROOT/.audit-ls-remote.err" | tr '\n' ' ')
      gap REMOTE-UNREACHABLE "$repo" "branch=$sb url=$VERIFY_URL err=$RS_ERR"
    elif [ -z "$RS_SHA" ]; then
      gap UNPUSHED-BRANCH "$repo" "branch=$sb (not on remote)"
    elif [ "$RS_SHA" != "$LOCAL_SHA" ]; then
      gap UNPUSHED-BRANCH "$repo" "branch=$sb local=${LOCAL_SHA:0:7} remote=${RS_SHA:0:7}"
    fi
  done < <(git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads)
  if [ -n "$M_REMOTE" ] && [ -n "$A_REMOTE" ] && [ "$M_REMOTE" != "$A_REMOTE" ]; then
    gap REMOTE-MISMATCH "$repo" "manifest=$M_REMOTE actual=$A_REMOTE"
  fi
  manifest_checks "$repo"
done < <(list_repos)
if [ "$JSON" -eq 1 ]; then
  printf '{"root":"%s","gapCount":%d,"gaps":[%s]}\n' "$ROOT" "$GAPS" "$JSON_GAPS"
else
  echo "audit: $GAPS gap(s) -> $OUT"
fi
[ "$GAPS" -eq 0 ]
