---
type: ADR
id: ESC-ADR-001
title: "ADR-ESC-001: muontrap Space-in-Path Build Constraint"
description: "Documents empirical root cause of muontrap/elixir_make failure when PWD contains spaces and the beta workaround keeping process-group isolation intact."
repo: escarlate
status: accepted
date: 2026-12-28
tags: [adr, grio, muontrap, elixir, build, beta]
---

# ADR-ESC-001: `muontrap` Space-in-Path Build Constraint

## Status
Accepted (2026-12-28)

## Context
`projects/grio` uses `muontrap ~> 2.1` (built via `elixir_make 0.10.1`) for OS
process-group timeouts and kills across `ac_verifier.ex`, `denial_suite.ex`, `hkit.ex`,
and `fast_check.ex`. When the checkout path contains spaces (such as `Arma Escarlate`),
`make` fails inside `deps/muontrap/Makefile` because target paths are unquoted and split
on whitespace (`No rule to make target '%.c'`).

Empirical symlink test: creating a space-free symlink pointing to the checkout does
**not** bypass the issue because `elixir_make` resolves the real absolute path back to
the directory containing spaces before invoking `make`.

## Alternatives Evaluated
1. **Keep `muontrap` + temp space-free staging (`grio:check-nospace`)** — preserves
   proven process-group kill isolation with zero runtime risk and works on any machine.
2. **Replace `muontrap` with Elixir `Port` wrapper** — loses native process-group cleanup
   of orphaned child trees on timeout without writing custom OS wrapper code.
3. **Replace `muontrap` with `erlexec`** — still compiles native C++ code and carries a
   heavier build footprint than `muontrap`.

## Decision
Keep `muontrap` through `beta` to preserve reliable process-group cleanup. Keep
`mise run preflight` failing closed when `$PWD` contains spaces, and provide
`mise run grio:check-nospace` to stage a clean temporary copy (excluding `.storage`,
`_build`, and `deps`) into a space-free directory under `${TMPDIR:-/tmp}`, run
`mix deps.get && mix format --check-formatted && mix compile --warnings-as-errors && mix test`,
and clean up automatically via `trap`. Re-evaluate in `v0.3` if space-containing local
checkouts remain common.

## Consequences
- GitHub Actions Linux runners use space-free paths and run `mise run grio:check` directly.
- Local checkouts under paths with spaces run `mise run grio:check-nospace` with zero
  manual symlinks or copied folders left behind.
