# Copilot Code Review Instructions — `escarlate`

Follow the shared policy in `Xbuka/lago/REVIEW.md` (`ref: main`). Humans remain accountable for merge approval; automated findings are advisory.

## Repository Role & Invariants
- **`escarlate`** is the Elixir/OTP repository housing `projects/grio` (Agent Control Plane / ACP) and `apps/hugo` (minimal open-closed agent runtime).
- **Strict `apps/hugo` boundary:** zero coupling to `chapeleira` or `grio`, and **no** native self-learning or autoresearch inside `hugo`.
- **Warnings as errors:** both apps compile with `--warnings-as-errors` and follow `mix format --check-formatted`.
- **Zero secrets, SQLite DBs, or local home paths** committed in git (`.storage/` stays untracked).

## Passes (Tag Every Finding)
- **Bugs:** OTP supervision/state edge cases, process-group timeout leaks (`muontrap`), silent error swallowing, missing fail-closed exits.
- **Security:** secret/token leakage, Unix socket permissions, sandbox bypasses, unsafe shell interpolation, workflow permission widening.
- **Compliance:** diff matches `Contract` (Intent, Spec, ACs, AST anchors, `verify_layers`), `lago/REVIEW.md`, and `lago/docs/glossary.yaml` terminology (`ACP`, `grio`, `hugo`).

## Severity & Noise Cap
- Distinguish **Important** (breaks behavior, violates `hugo` boundary, weakens tests/security, leaks secrets/paths) vs **Nit** (minor polish).
- Report at most **5 nits** per pull request; summarize extras as a count.
- Do **not** report formatting issues already enforced by `mix format`, generated files, `_build/`, `deps/`, `.storage/`, or legacy debt listed in `ADR-004` unless touched by the diff.
