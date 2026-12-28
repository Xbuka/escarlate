<!-- escarlate PR template: Agent Control Plane (grio, Elixir/OTP) + minimal open-closed agent runtime (hugo, zero self-learning). Keep concise; full audit detail lives in PR Artifacts (`Contract` + mandatory `Proof`). -->

## Intent & Spec Traceability
- **Milestone / Spec / Task:** `<ESC-M-... / ESC-S-... / ESC-T-...>` (Issue/Link)
- **Why:** <1–2 sentences on the ACP or agent runtime problem solved and system impact>

## Execution & Routing Summary
- **Agent / Model:** <e.g., Claude / Codex / Antigravity / grio>
- **Cost / Run Record:** <`record_id`, `cache_mode`, USD or `N/A — deterministic/local`>
- **Scope:** <Affected `apps/hugo/`, `projects/grio/`, or AST/module symbols — no line numbers>
- **Key Decisions:** <Open-closed extension points, OTP supervision, or retry/escalation choices>

## Risk & Review Focus (Where to Look)
- **Blast Radius:** <Low / Medium / High — supervision trees, event log, or Plane 2 lease handling>
- **Boundary Invariant:** <Confirm `hugo` has ZERO coupling to `chapeleira`/`grio` and NO native self-learning>
- **Security & Auth Impact:** <Unix socket permissions, secret injection, sandbox isolation, `gitleaks`>
- **Uncertainties / Trade-offs:** <Native NIF/`muontrap` path constraints, external remote requirements, or backlog>

## Verification & Gates

### Core (Required)
- [ ] `apps/hugo` checks passed (`mix format --check-formatted && mix compile --warnings-as-errors && mix test`)
- [ ] `projects/grio` checks passed (`mise run preflight && mix format --check-formatted && mix compile --warnings-as-errors && mix test`)
- [ ] Spec ACs, ADLC contracts & `gitleaks` passed (`validate_adlc.ts && gitleaks detect`)
- [ ] PR Artifacts published: `Contract` + **mandatory `Proof`** (HEAD SHA)

### Extended Layers (Required only when declared in Spec `verify_layers` — else `N/A`)
| Layer | Status | Command / Proof Artifact |
| --- | --- | --- |
| Contract / Schema (`run_record/1`, RPC/event payloads) | `PASS` / `N/A` | |
| Property / Fuzz (`PropEr`) | `PASS` / `N/A` | |
| Static Analysis (`Dialyzer` + `Credo`) | `PASS` / `N/A` | |
| OTP Fault / Supervision & Retry Drill | `PASS` / `N/A` | |
| Performance / Concurrency | `PASS` / `N/A` | |
| Security / Sandbox (socket `0600`, secret redaction) | `PASS` / `N/A` | |
| E2E / Smoke / Acceptance | `PASS` / `N/A` | |
| Release Dry-Run (`milestone_release.ts --dry-run` + `SHA256SUMS`) | `PASS` / `N/A` | |
