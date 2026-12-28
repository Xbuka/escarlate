# escarlate — Agent Entrypoint (< 1 page)

- **Brain:** `Xbuka/lago` (`ref: main`) — read `AGENTS.md`, `STATUS.md`, `REVIEW.md`, `docs/glossary.yaml` (matched terms only), and `docs/adr/ADR-004-alpha-snapshot-and-beta-backlog.md`.
- **Role:** Agent Control Plane (`projects/grio`, Elixir/OTP) + minimal open-closed agent runtime (`apps/hugo`, zero self-learning).

## Commands
- Preflight (space-free path check): `mise run preflight`
- `hugo` full check: `mise run hugo:check` (`format`, `compile --warnings-as-errors`, `test`)
- `grio` format: `(cd projects/grio && mix format --check-formatted)`
- `grio` full check (requires space-free `$PWD`): `mise run grio:check`
- Secret scan: `gitleaks detect --no-git --source . --config .gitleaks.toml --no-banner --redact`

## Conventions & Guardrails
- PR-only into `main` with Option A PR Artifacts (`Contract` + mandatory HEAD-pinned `Proof`, `Review`, `Decisions`).
- Never couple `apps/hugo` to `chapeleira` or `grio`; never add native self-learning or autoresearch inside `hugo`.
- Never commit `.storage/` SQLite databases or unreviewed secrets; keep exact canary fingerprints in `.gitleaksignore`.
- **2-mistake rule:** add a line here only after an agent repeats the same mistake twice.

## Things Agents Get Wrong
- `projects/grio` depends on `muontrap` (`elixir_make`), which fails to compile inside paths containing spaces (like `Arma Escarlate`).
- `test/grio/setup/plan_test.exs` requires an authenticated `origin` remote in local temp test runs (passes in GitHub Actions).
