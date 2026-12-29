# `grio` — Agent Map & Invariants

## Slice Map
- `state` — append-only SQLite WAL event log, redaction before insert, task projection, restart recovery
- `trace` — W3C trace context per task attempt, allowlisted spans, OTLP JSON writer
- `tasks` — risk-based attempt/time policy, one supervised runner per task attempt
- `escalation` — escalation packet, bounded queue (5), human answer resume/close, 7-day `needs-owner` block rule
- `evidence` — canonical `run_record/1` emitter & validator with retry lineage
- `cycle` — end-to-end autonomous ADLC cycle runner (lease + retry loop + hugo + judge + `run_record/1`)
- `lease` — atomic Plane 2 lease contract (`plane2_lease/1`), port/adapters (`GhAdapter`, `MemoryAdapter`), WAL durability
- `capabilities` — versioned capability registry, envelope, read-only `repo.*`/`state.*`
- `harness` — `hkit` via MuonTrap (`harness.verify` receipt) and explicit-trigger `harness.fast_check`
- `sandbox` — separate OS-process code-mode runner, script policy, OS sandbox
- `intent` — intent contract, design packet, JUDGE gate before task materialization
- `verify` — independent AC recipe verifier bound to the tree hash
- `review` — PR contract body
- `setup` — `grio.setup` inspect / dry-run plan / read-back verify
- `metrics` — metric dictionary and deterministic rollup

## Invariants
- No `Code.eval_*` of model input in the main BEAM.
- Redaction via `tempo-redact` CLI before any durability write (fail-closed on unavailability).
- State DB path: absolute, defaults to `.storage/orchestrator/state.db` resolved via git common dir.
- Vertical slice: code under `lib/grio/<slice>/`, tests under `test/grio/<slice>/`.
- Pure functions for decisions; I/O at slice edge; `@spec` on public functions.
- Tests name AC IDs; no mocks of own modules.
- Never commit `.storage/` SQLite databases.

## Check Command
```bash
mise run grio:check          # space-free $PWD (CI)
mise run grio:check-nospace  # local checkouts with spaces in $PWD
```
