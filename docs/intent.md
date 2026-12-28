---
type: Intent
id: ESC-INT-001
title: "Repo Intent — escarlate (ACP & Minimal Agent Runtime)"
description: "Scope, strict open-closed split between hugo and grio, non-goals, and invariants for the Elixir/OTP Agent Control Plane."
repo: escarlate
pause: false
rag_index: true
tags: [boiuna, escarlate, intent, elixir, otp, acp, hugo, grio]
related:
  - docs/vision/VISION.md
  - https://github.com/Xbuka/quilombo/blob/main/docs/intent.md
created: 2026-12-28
updated: 2026-12-28
---

# Repo Intent — `escarlate`

> Local intent for **`escarlate`**, governed by the global Boiuna direction in
> `Xbuka/quilombo` (`docs/intent.md`).

## 1. Purpose

Deliver the Elixir/OTP **Agent Control Plane (ACP)** (`grio`) and a minimal, extensible
**agent runtime** (`hugo`) capable of running the **ADLC** reliably with crash recovery,
isolated worktrees, real retry feedback, async human escalation, and full tracing.

## 2. Strict Separation (`hugo` vs. `grio`)

- **`apps/hugo` (minimal agent product):** owns only the model loop, provider API (frontier +
  `capoeira`), sessions, tool registry, extension/mods bus, RPC/CLI agent-first surface,
  config hierarchy, and tracing hooks. **Zero dependency on `grio` or `chapeleira`.**
  **Explicit rule: `hugo` contains NO native self-learning or autoresearch loop.**
- **`projects/grio` (Agent Control Plane / ACP):** depends on `hugo` by path and adapts it
  strictly through extension points (never patching `hugo`'s core). Orchestrates the ADLC
  pipeline, durable event log, sandbox execution, retries, async `decision inbox`, and
  graduated autonomy. Calls `chapeleira` only as an optional external CLI/JSON tool.

## 3. Non-Goals

- Never couples `hugo` to owner workflows, `chapeleira`, or `tempo`.
- Never performs autonomous merges outside calibrated, owner-approved policy (L4 stays off).
- Never exposes an unauthenticated network port (local Unix domain socket `0600` only).
- Never replaces deterministic verification (`chapeleira/caimana`) with LLM self-reports.
- Never embeds self-improvement/autoresearch inside `hugo` (that lives in `paje`).

## 4. Non-Negotiable Invariants

1. **Zero lost acknowledged events:** SQLite WAL event log is the durable source of truth;
   crash recovery rebuilds state with `lost_ack_events == 0`.
2. **Real retry ownership:** up to 3 automatic retries with escalating structured feedback
   (1: unit/lint, 2: integration/ratchet, 3: E2E/contract); then escalate asynchronously
   with `needs-owner` label (block milestone after 7 days with no response).
3. **Fail-closed gates:** missing receipt, uncalibrated judge, sandbox denial, or invalid
   config blocks task completion.
4. **Trace propagation:** pass W3C `TRACEPARENT` across `grio -> hugo -> chapeleira` so
   every span joins a single attempt trace; redact secrets/PII before persistence.
5. **No tracked runtime state:** `.storage/` (including `state.db*`) never enters git.
6. **Kill switch:** respect `pause: true` in global or local intent.
