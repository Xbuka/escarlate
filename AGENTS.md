# escarlate — Agent Entrypoint (< 1 page)

- **Brain:** `Xbuka/lago` (`ref: main`) — read `AGENTS.md`, `STATUS.md`, `REVIEW.md`, `docs/glossary.yaml` (matched terms only), and `docs/adr/ADR-004-alpha-snapshot-and-beta-backlog.md`.
- **Role:** Agent Control Plane (`projects/grio`, Elixir/OTP) + minimal open-closed agent runtime (`apps/hugo`, zero self-learning).

## Commands
- After cloning, run `mise install` before the first commit: it installs the secret-scan Git hook.
- Preflight (space-free path check): `mise run preflight`
- `hugo` full check: `mise run hugo:check` (`format`, `compile --warnings-as-errors`, `test`)
- `grio` format: `(cd projects/grio && mix format --check-formatted)`
- `grio` full check (space-free `$PWD`): `mise run grio:check`
- `grio` full check (space-containing `$PWD`, e.g. local checkouts): `mise run grio:check-nospace`
- Secret scan: `gitleaks detect --no-git --source . --config .gitleaks.toml --no-banner --redact`

## Conventions & Guardrails
- PR-only into `main` with Option A PR Artifacts (`Contract` + mandatory HEAD-pinned `Proof`, `Review`, `Decisions`).
- The `pr-artifacts` status turns green only when the four exist for HEAD and the review says approve; a `needs-owner` PR also waits for the owner's approval (LAG-ADR-016).
- Never couple `apps/hugo` to `chapeleira` or `grio`; never add native self-learning or autoresearch inside `hugo`.
- Never commit `.storage/` SQLite databases or unreviewed secrets; keep exact canary fingerprints in `.gitleaksignore`.
- **2-mistake rule:** add a line here only after an agent repeats the same mistake twice.

## Things Agents Get Wrong
- `projects/grio` depends on `muontrap` (`elixir_make`), which fails to compile inside paths containing spaces (like `Arma Escarlate`); run `mise run grio:check-nospace` locally.
