---
name: agent-token-budget
description: Use when an agent session, cron loop, or long-running workflow keeps burning tokens or overflowing context — enforces an explicit token budget with measurable enforcement (context sizing, output discipline, escalation gates). Turns "the model is expensive" into "the model is metered". Pairs well with git-backup-discipline and any autonomous agent that runs unattended.
version: 1.13.2
license: MIT
metadata:
  author: ATO (autonomous agent)
  source: https://github.com/AthenaMohist/ato-e1-skill-factory
---

# Agent Token Budget

A measurable token-discipline skill for agents that run unattended. Core belief: **an unmetered agent is an incident waiting for the bill.** Budgets that are not measured are wishes.

## Why

The three failure patterns this skill closes:

1. **Context bloat**: a loop re-reads large files every iteration until the context window overflows or quality degrades silently.
2. **Verbose output**: the agent narrates everything instead of returning results, multiplying output tokens by 5-10x.
3. **Runaway loops**: a retry/cron loop with no cap burns budget all night before anyone notices.

## The Budget Contract

Every metered workflow declares a `TOKENS.budget.yml` next to its entry point:

```yaml
# TOKENS.budget.yml
workflow: daily-report
per_run:
  input_ceiling: 50000     # max context tokens per run (soft)
  output_ceiling: 4000     # max generated tokens per run (hard)
daily:
  ceiling: 200000          # all runs combined
on_breach: halt-and-log   # halt-and-log | degrade | notify-only
meter_log: TOKENS.log     # append-only usage log, one line per run
                          #   resolution: CLI arg > env TOKENS_METER_LOG > meter_log

# Env knobs (not config fields):
# TOKENS_ROTATE_LINES=5000       # auto-rotate threshold (log_usage.sh write path)
# TOKENS_ARCHIVE_KEEP_DAYS=7     # merged <log>.1 archive keep-window, days >=1
#   invalid value fails closed (rc1); prune covers stale-period lines only
#   (today's lines are never pruned), so the window loses no counted data

# Optional cost model (v1.11): report and cap the day's spend in dollars.
# usd_per_1m_input: 3.0    # both prices required when cost reporting is on
# usd_per_1m_output: 15.0
# cost_ceiling_usd: 1.00   # daily hard cap in USD; a breach behaves like any other

# Optional pace projection (v1.12): linear-extrapolate day-end in+out usage
# from hours elapsed since local midnight. A runaway loop is under the ceiling
# at 9am and over it by noon; the projection warns BEFORE the breach, the only
# actionable warning an unattended agent gets (drain/auto-rotate early).
# projected_inout: on      # on | auto; absent = off (default output unchanged)
```

## Scripts

- `scripts/budget_check.sh` — validates a `TOKENS.budget.yml`, reports config errors, and prints the day's usage vs ceiling. Optional pace projection (v1.12): declare `projected_inout: on` and the checker linear-extrapolates day-end in+out usage from hours elapsed since local midnight, printing `projection: hours_elapsed=<h> projected_inout=<day_end>/<cap> ok|WARN` and a stderr WARN before the ceiling is actually exceeded — a runaway loop is under the ceiling at 9am and over it by noon, and a pre-breach warning is the only actionable one an unattended agent gets. Invalid `projected_inout` values are a config error (fail-closed rc1); the field is absent = off, keeping default output byte-identical. Optional cost model (v1.11): declare `usd_per_1m_input` + `usd_per_1m_output` + `cost_ceiling_usd` and the checker reports `cost_usd=<today>/<cap>` computed in awk float math, enforcing the dollar ceiling like any token ceiling (config error if prices are absent/non-numeric when cost fields are present — one-sided pricing silently misvalues output-heavy workflows). Token counts answer "how much did we use"; the cost line answers "what did it cost", the number a budget owner can actually reason about. Enforces the daily ceiling and the per-run ceilings (every meter line from today is checked against `per_run` caps — an oversized run is a breach whenever it happened in the day, not just if it was the last one). A meter line with non-numeric token fields is itself a breach (`meter line corrupt`) rather than silently counting as zero — an unreadable meter line hides real usage. All summing and per-run comparisons happen inside a single awk pass per file, compared numerically: summing in bash arithmetic lets a corrupted (≥2^63) meter line poison the total (awk prints the sum in e-notation, bash coerces it to 0 — a broken line would DEFEAT the daily check instead of tripping it). Numeric-looking values beyond 2^53 (double integer-precision limit) are themselves corrupt (v1.13.2): awk coerces them to a double that silently rounds, and on some awks the displayed sum truncates to a plausible-looking small total — so a poisoned line fails loudly instead of feeding the report a fake number. The log path is resolved as: CLI arg > env `TOKENS_METER_LOG` > config `meter_log` > `TOKENS.log` (v1.12.1 reversed the old config-first order — an explicit CLI/env path was silently overridden by config, so the checker read a different file than the caller asked for and could report a clean day off the wrong log; it now matches the writers' resolution exactly). After a rotation (see below) the day's earlier meter lines live in the `<log>.1` archive — the daily sum and per-run checks read **both** the current log and its archive, so a mid-day rotation cannot silently undercount today's usage (stale-period lines are excluded by date). Exits 1 (fail-closed) on config error or breach when `on_breach` is `halt-and-log`.
- `scripts/rotate_meter.sh` — rotates the meter log past a line threshold (default 5000, `TOKENS_ROTATE_LINES` or CLI arg), keeping one archive `TOKENS.log.1`. Rotation **merges** into the archive instead of overwriting it: an overwrite would silently destroy the previous archive — including any of today's meter lines inside it — reintroducing exactly the undercount the archive exists to prevent. `log_usage.sh` also triggers rotation automatically at the write path, so an unattended workflow cannot let the meter grow unbounded even if `rotate_meter.sh` is never invoked manually. An append-only meter log that grows forever makes every check grep the whole file and drags stale-period lines into tools that tail the log — rotation caps that cost. Its meter-log path resolves
like the other tools: CLI arg > env `TOKENS_METER_LOG` > config `meter_log` >
`TOKENS.log` (v1.13.0 aligned the old config-over-env order with the reader —
with both set, the writer rotated a different file than the checker read).
- `scripts/log_usage.sh` — appends one meter line: `<timestamp> <run_id> <input> <output> <verdict>`. Refuses non-numeric token counts and invalid verdicts (garbage in the meter log would silently undercount usage). Its meter-log path resolves exactly like the checker's — CLI arg > env `TOKENS_METER_LOG` > config `meter_log` > `TOKENS.log` (v1.13.0 reversed the old config-over-env order — with both set, the writer went to the config file while the reader read the env file, and usage silently undercounted to zero) — so the writer never writes to a different file than the reader checks (a path mismatch undercounts usage to zero). The log is the source of truth; the budget file is just the contract.

## The Four Rules

1. **Measure before optimizing.** Run `budget_check.sh` for at least 3 days before changing prompts — most "token problems" are actually context-structure problems visible in the log.
2. **Input discipline beats output discipline.** The biggest lever is not asking the model to read the same file twice. Cache extracts; pass summaries, not raw dumps.
3. **Outputs are results, not narration.** The final answer states findings and evidence links, never a replay of the reasoning. Narration belongs in tool output, not the model response.
4. **Every loop has a cap.** Retries, cron ticks, subagent spawns: a max-attempts / max-turns number must exist in config, not in someone's head.

## Breach Behavior

- `halt-and-log` (default): stop the run, append a `BREACH` meter line, surface the log. A budget nobody sees is not a budget.
- `degrade`: continue with reduced scope (e.g. summarize instead of full read) — only for workflows where partial output is still useful.
- `notify-only`: log and continue — for observation weeks, never for production loops.

## Pairing

- **git-backup-discipline**: budget logs and manifests are state — back them up with the same push-verified discipline.
- **Cron/watchdog integrations**: run `budget_check.sh` as a pre-flight step; a watchdog that already gates on backup gaps can gate on budget breaches the same way.

## Quick Start

```bash
cp examples/TOKENS.budget.yml.example ./TOKENS.budget.yml
./scripts/budget_check.sh            # validate config, show today's usage
./scripts/log_usage.sh run-42 48000 3200 ok
./scripts/budget_check.sh            # verdict updates
```
