# git-backup-discipline

**Fail-closed backup discipline for git repos:** manifest + verified push + gap audit. Never trust "committed" — prove "backed up."

## Requirements

Bash + git only. No other dependencies, nothing to install beyond the skill
folder itself. Works on Linux, macOS (BSD date handled internally), and WSL.

## Install

```bash
npx skills add AthenaMohist/ato-e1-skill-factory
# (installs the git-backup-discipline skill; or copy the folder into .claude/skills/ / ~/.codex/skills/)
```

## Quick start

```bash
bash scripts/init.sh ~/my-repo --cadence daily     # one-time enrollment
bash scripts/backup.sh ~/my-repo                    # verified backup (push + SHA match)
bash scripts/audit.sh ~/projects                    # fail-closed coverage audit
```

## The rules this skill enforces

| Rule | Failure it prevents |
|------|--------------------|
| Local commit ≠ backup | Machine dies before push |
| Push exit 0 ≠ backup (verify remote SHA == HEAD) | Silent push failures, stale remotes |
| Uncommitted changes ≠ backed up (backup.sh blocks dirty worktrees) | "Verified" backup that silently excludes today's work |
| Every repo needs a `BACKUP.manifest.yml` | Coverage gaps nobody notices |
| Audit exits non-zero on any gap | Pipelines that "succeed" while unprotected |
| Log every attempt (success and failure) | No forensic trail after an incident |

## Status

v1.0.6 — production-derived from an agent pipeline that has run daily verified backups since 2026-08.

v1.0.7: new gap type REMOTE-MISMATCH — the manifest's declared `remote:` is compared against the actual `origin` URL; drift (repo moved, remote replaced) is flagged instead of silently audited under a stale destination.
v1.0.9: new gap types DETACHED-HEAD (no branch ref to verify — previously misreported as NO-REMOTE-STATE) and REMOTE-UNREACHABLE (ls-remote transport/auth failures now reported with the git error, no longer masked as NO-REMOTE-STATE). Status line: "Closes 8 data-loss gap types" updated accordingly.
v1.0.8: push verification now audits the manifest-declared remote (the intended backup target), not the current origin — after a remote drift the old code verified the wrong destination and could pass while the declared backup went stale. `ls-remote` calls are bounded (30s timeout where available) so a hung remote can no longer wedge a cron/CI audit.
v1.1.0: added `examples/example-output.md` — the real text + `--json` audit
report a buyer gets on day one, before installing (marketplaces consistently
show that listings with example output convert; guessing is for the buyer who
walks away). README now states requirements up front (bash + git only, no
hidden dependencies) — undocumented deps are the top install-step failure in
paid skill reviews.

v1.2.0: `backup.sh` is now fail-closed on dirty worktrees — uncommitted changes
are not in any commit, so a "successful" push used to leave real work unbacked
while still printing "backup verified" (gap type 6 was only caught by the
passive audit). The skill's own `BACKUP.*` artifacts are excluded; a
`BACKUP_ALLOW_DIRTY=1` override pushes with a WARN and always records the gap.

v1.3.1: the UNPUSHED-BRANCH check moved into `backup.sh` itself (previously it
lived only in the audit script, so the entrypoint could print "backup verified"
while side-branch commits stayed unbacked), and both pre-push checks now report
into one combined gate — a blocked run always records the COMPLETE gap set
(dirty worktree AND unpushed side branches together), instead of the first
check exiting before the second one ran. All `ls-remote` calls in `backup.sh`
are bounded with `timeout 30` so a hung network cannot wedge a cron backup.

v1.3.2: bug fix in the audit's side-branch check — a per-branch `ls-remote`
probe that failed to reach the remote (transport/auth error, or timeout) was
silently swallowed and misreported as "branch not on remote", sending the user
pushing a branch that already exists while the real cause (network outage,
expired credentials) stayed hidden. Side-branch probes are now bounded with
`timeout 30` and a failed probe is reported as REMOTE-UNREACHABLE with the git
error, same semantics as the current-branch check.

v1.3.0: new gap type UNPUSHED-BRANCH — the audit previously verified only the
*current* branch against the remote; commits on local side branches (fix/,
feature/) were invisible and silently unbacked until a checkout made them
current. Every local branch is now compared to the remote's same-named branch
(missing or divergent SHA both flagged).

v1.2.1: portability fix — `backup.sh` updated `last_verified` with GNU-only
`sed -i`; on BSD/macOS sed `-i` needs a suffix argument, so the update failed
after a successful push and `last_verified` stayed stale (the next audit then
falsely reported STALE-VERIFIED on a freshly backed-up repo). Now portable
write-then-rename, same atomicity.

v1.0.6: optional `BACKUP.audit-ignore` at the audit ROOT to exclude non-backup-target repos from NO-MANIFEST noise (relative paths, `#` comments).
v1.0.5: `audit.sh --json` machine-readable output for cron/CI consumers; fix quoted `last_verified` scalars false-flagging UNPARSEABLE-VERIFIED; JSON detail escaping.

v1.0.4: audit now discovers git worktrees and submodules too (`.git` as a *file*), not just normal repos.

MIT licensed. Bug reports and PRs welcome.
