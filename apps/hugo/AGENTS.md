# `hugo` — Agent Map & Invariants

> Minimal open-closed Elixir agent runtime (`ADR-003`).

## Scope

- Standalone Mix app at `apps/hugo/`: app `:hugo`, module prefix `Hugo`.
- Zero dependency on `chapeleira` or `grio`; built-in `JSON` only (no jason).
- **Zero native self-learning or autoresearch loop** (`ADR-003`).
- Elixir `~> 1.20`, `warnings_as_errors: true`, empty supervisor at boot.

## Repository Map

- `mix.exs` — project config; `deps` must stay empty of `chapeleira`/`grio` path deps.
- `lib/hugo/application.ex` — OTP entry; boots `Hugo.Supervisor` (`one_for_one`).
- `test/hugo/` — vertical-slice tests mirrored under `lib/hugo/<slice>/`.

## Non-Negotiable Invariants

1. No dependency on `chapeleira` or `grio`; `projects/grio` consumes this app by path.
2. Zero native self-learning or autoresearch inside `apps/hugo` (`ADR-003`).
3. Files `<= 750` lines formatted; split at the cap, never squeeze.
4. `mix format --check-formatted`, `mix compile --warnings-as-errors`, and `mix test` must pass (`mise run hugo:check`).
5. Do not commit build artifacts (`_build/`, `deps/`); see `.gitignore`.

## NIF Policy

- Port/external Rust binary is the default.
- A NIF needs a profiled bottleneck, ships a pure-Elixir fallback, catches/logs/surfaces errors, uses dirty schedulers for long work, and its crate respects the two-Rust-crates invariant.
- `mix.exs` has no Rustler/NIF dependency.

## Verification

```bash
mise run hugo:check   # deps, format, compile --warnings-as-errors, test
```
