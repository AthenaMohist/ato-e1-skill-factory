#!/usr/bin/env bash
# backup.sh — verified backup: push + remote SHA match + log. Exits non-zero on any failure.
# usage: bash backup.sh /path/to/repo
# Dirty worktree: uncommitted changes are NOT in any commit, so a successful push
# still leaves real work unbacked (gap type 6). Fail-closed default: exit 1 and
# record the gap. Set BACKUP_ALLOW_DIRTY=1 to push anyway (WARN logged, gaps still recorded).
# Side branches: commits on branches other than the current one are not pushed by
# this script and are invisible to the HEAD verification below (UNPUSHED-BRANCH).
# Fail-closed default: exit 1 and record the gap per stale branch. Set
# BACKUP_ALLOW_SIDE_BRANCH=1 to push the current branch anyway (WARN logged, gaps still recorded).
set -uo pipefail
REPO="${1:?usage: backup.sh /path/to/repo}"
cd "$REPO"
[ -f BACKUP.manifest.yml ] || { echo "no BACKUP.manifest.yml — run init.sh first" >&2; exit 2; }
BRANCH=$(git rev-parse --abbrev-ref HEAD)
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
HEAD_SHA=$(git rev-parse HEAD)
LOG_LINE="$TS push"
# Gap type 8 (detached HEAD) at the primary entrypoint: abbrev-ref returns the
# literal "HEAD", so a push would target no real branch and fail with a
# misleading PUSH-FAILED. Fail-closed with the specific gap instead.
if [ "$BRANCH" = "HEAD" ]; then
  echo "$TS DETACHED-HEAD sha=$HEAD_SHA (not on any branch — commits are only reachable from reflog and will be garbage-collected)" >> BACKUP.gaps
  echo "$LOG_LINE BLOCKED (detached HEAD) sha=$HEAD_SHA" >> BACKUP.log
  echo "BACKUP BLOCKED: detached HEAD — checkout/attach a branch before backing up." >&2
  exit 1
fi

# Gap type 6 (uncommitted worktree changes) at the primary entrypoint, not only in audit.
# The discipline's own artifacts (BACKUP.manifest.yml/log/gaps) are untracked by design and excluded.
DIRTY=$(git status --porcelain | grep -v " BACKUP\.\(manifest\.yml\|log\|gaps\)" || true)
BLOCK_DIRTY=0
if [ -n "$DIRTY" ] && [ "${BACKUP_ALLOW_DIRTY:-0}" != "1" ]; then
  echo "$TS DIRTY-WORKTREE push blocked sha=$HEAD_SHA (uncommitted changes would NOT be backed up; set BACKUP_ALLOW_DIRTY=1 to override)" >> BACKUP.gaps
  echo "$LOG_LINE BLOCKED (dirty worktree) sha=$HEAD_SHA" >> BACKUP.log
  BLOCK_DIRTY=1
elif [ -n "$DIRTY" ]; then
  echo "$TS DIRTY-WORKTREE override push sha=$HEAD_SHA" >> BACKUP.gaps
  echo "$LOG_LINE WARN (dirty worktree override) sha=$HEAD_SHA" >> BACKUP.log
fi

# UNPUSHED-BRANCH at the primary entrypoint, mirroring the audit-side check: a
# verified push of the current branch says nothing about commits on other local
# branches — those exist only locally until someone checks them out.
SIDE_ALLOW=${BACKUP_ALLOW_SIDE_BRANCH:-0}
SIDES_BLOCKED=0
while IFS= read -r sb; do
  [ "$sb" = "$BRANCH" ] && continue
  LOCAL_SHA=$(git rev-parse "refs/heads/$sb" 2>/dev/null || echo "")
  [ -n "$LOCAL_SHA" ] || continue
  if command -v timeout >/dev/null 2>&1; then
    RS_SHA=$(timeout 30 git ls-remote origin -h "refs/heads/$sb" 2>/dev/null | cut -f1)
  else
    RS_SHA=$(git ls-remote origin -h "refs/heads/$sb" 2>/dev/null | cut -f1)
  fi
  if [ -z "$RS_SHA" ]; then
    echo "$TS UNPUSHED-BRANCH branch=$sb sha=${LOCAL_SHA:0:7} (branch absent from remote)" >> BACKUP.gaps
    SIDES_BLOCKED=$((SIDES_BLOCKED+1))
  elif [ "$RS_SHA" != "$LOCAL_SHA" ]; then
    echo "$TS UNPUSHED-BRANCH branch=$sb local=${LOCAL_SHA:0:7} remote=${RS_SHA:0:7}" >> BACKUP.gaps
    SIDES_BLOCKED=$((SIDES_BLOCKED+1))
  fi
done < <(git for-each-ref --format='%(refname:short)' refs/heads)
if [ "$SIDES_BLOCKED" -gt 0 ] && [ "$SIDE_ALLOW" != "1" ]; then
  echo "$LOG_LINE BLOCKED ($SIDES_BLOCKED unpushed side branch(es)) sha=$HEAD_SHA" >> BACKUP.log
elif [ "$SIDES_BLOCKED" -gt 0 ]; then
  echo "$LOG_LINE WARN ($SIDES_BLOCKED unpushed side branch(es), override) sha=$HEAD_SHA" >> BACKUP.log
fi

# Single combined gate: both pre-push conditions report before exiting, so a
# blocked run always records the COMPLETE gap set (no audit/entrypoint mismatch).
if { [ "$SIDES_BLOCKED" -gt 0 ] && [ "$SIDE_ALLOW" != "1" ]; } || [ "$BLOCK_DIRTY" = "1" ]; then
  echo "BACKUP BLOCKED: pre-push checks failed — see BACKUP.gaps for the full gap set (side branches: set BACKUP_ALLOW_SIDE_BRANCH=1; dirty worktree: commit first or set BACKUP_ALLOW_DIRTY=1)." >&2
  exit 1
fi

if ! git push origin "$BRANCH" 2>>BACKUP.log; then
  echo "$TS PUSH-FAILED sha=$HEAD_SHA (push rejected — remote state unknown)" >> BACKUP.gaps
  echo "$LOG_LINE FAIL (push rejected) sha=$HEAD_SHA" >> BACKUP.log
  echo "BACKUP FAILED: push did not succeed" >&2; exit 1
fi
# Bounded verification: a hung ls-remote must not wedge the backup in cron/CI
# (same bound as the audit side).
if command -v timeout >/dev/null 2>&1; then
  REMOTE_SHA=$(timeout 30 git ls-remote origin -h "refs/heads/$BRANCH" 2>/dev/null | cut -f1)
else
  REMOTE_SHA=$(git ls-remote origin -h "refs/heads/$BRANCH" 2>/dev/null | cut -f1)
fi
if [ "$REMOTE_SHA" != "$HEAD_SHA" ]; then
  echo "$TS SHA-MISMATCH sha=$HEAD_SHA remote=${REMOTE_SHA:-none} (remote does not match HEAD)" >> BACKUP.gaps
  echo "$LOG_LINE FAIL (sha mismatch head=$HEAD_SHA remote=${REMOTE_SHA:-none})" >> BACKUP.log
  echo "BACKUP FAILED: remote SHA != HEAD (exit code lied — this is why we verify)" >&2; exit 1
fi
echo "$LOG_LINE OK sha=$HEAD_SHA" >> BACKUP.log
# Portable manifest update: `sed -i` (no suffix) is GNU-only — on BSD/macOS sed
# `-i` expects a backup-suffix argument and the command errors (or treats the
# pattern as the suffix), leaving last_verified stale so the next audit falsely
# reports STALE-VERIFIED. Write-then-rename is portable and atomic.
TS_ESC=$(printf '%s' "$TS" | sed 's/[&|]/\\&/g')
sed "s/^last_verified: .*/last_verified: $TS_ESC/" BACKUP.manifest.yml > BACKUP.manifest.yml.tmp \
  && mv -f BACKUP.manifest.yml.tmp BACKUP.manifest.yml
echo "backup verified: remote $BRANCH @ ${HEAD_SHA:0:7}"
