---
type: Vision
id: ESC-VIS-001
title: "Repo Vision — escarlate (hugo & grio)"
description: "One-way dependency architecture, OTP ACP server design, and autonomous ADLC sequence flow for hugo and grio."
repo: escarlate
rag_index: true
tags: [boiuna, escarlate, vision, elixir, otp, acp, adlc, hugo, grio]
related:
  - docs/intent.md
  - https://github.com/Xbuka/quilombo/blob/main/docs/vision/VISION.md
created: 2026-12-28
updated: 2026-12-28
---

# Repo Vision — `escarlate`

> *A Arma Escarlate* (Book 1): **Hugo** learns by acting inside clear boundaries; **Griô**
> advises with wisdom and holds the whole picture together.

## 1. One-Way Dependency Architecture

```mermaid
flowchart TB
    subgraph EXT["Clients (thin)"]
        CLI["CLI / Mix / API client"]
        GH["GitHub Issues / PR Lease (Plane 2)"]
    end

    subgraph GRIO["projects/grio (Agent Control Plane — Elixir/OTP)"]
        SRV["Unix Socket Server (0600, fail-closed auth)"]
        PIPE["ADLC Pipeline (INTENT -> SPEC -> TASKS -> JUDGE -> VERIFY -> BASELINE)"]
        LOG["SQLite WAL Event Log + Trace Store"]
        RETRY["Retry Loop (max 3) + Async Decision Inbox"]
        SBX["OS Sandbox Runner (code-mode / isolated worktree)"]
    end

    subgraph HUGO["apps/hugo (Minimal Agent Core — open-closed)"]
        LOOP["Model Loop + Provider API + Sessions"]
        BUS["Extension / Mods Bus + Tool Registry"]
        RPC["Agent-first RPC/CLI + Trace Hooks"]
    end

    subgraph DEPS["External Services (protocols only)"]
        CHAP["chapeleira CLI/JSON (optional, TRACEPARENT)"]
        CAP["capoeira / Frontier HTTP (OpenAI-compat)"]
        TMP["tempo (palavras routes + saci Judge + mefisto)"]
    end

    CLI --> SRV
    GH --> SRV
    SRV --> PIPE
    PIPE --> LOG
    PIPE --> RETRY
    PIPE --> SBX
    PIPE -->|"path dep + extensions only"| BUS
    BUS --> LOOP
    RPC --> LOOP
    LOOP -->|"HTTP OpenAI-compat"| CAP
    PIPE -.->|"CLI/JSON + TRACEPARENT"| CHAP
    PIPE -.->|"route / qualitative judge"| TMP
    LOG -->|"OTLP traces + events"| TMP
```

### Key Design Choices
- **Open-closed `hugo`:** feature parity (skills, rules, subagents, MCP, hooks/mods, memory,
  checkpoints, scheduling) attaches as extensions — never hardcoded owner workflow.
- **No native self-learning in `hugo`:** `hugo` stays small and predictable; learning and
  experimentation happen outside via `tempo/mefisto` and `paje`.
- **Server-first `grio`:** long-running local OTP server over Unix domain socket (`0600`)
  with JSON protocol first; CLI and any future web UI are thin clients.
- **Optional `chapeleira`:** if absent, `grio` skips the bridge or falls back while keeping
  fail-closed verification.
- **Graduated autonomy:** L1 (human merges, critical/high), L2 (supervised loop), L3
  (low-risk pilot only after measured targets + kill switch + audit), L4 disabled.

## 2. Autonomous ADLC Execution Flow

```mermaid
sequenceDiagram
    participant Owner as Owner (async)
    participant GH as GitHub Lease (Plane 2)
    participant Grio as escarlate/grio (ACP)
    participant Pal as tempo/palavras (Ladder)
    participant Hugo as escarlate/hugo
    participant Eng as capoeira / Frontier
    participant Caim as chapeleira/caimana
    participant Saci as tempo/saci (Judge)

    Owner->>GH: Approved Intent / ready Task Issue
    GH-->>Grio: Claim atomic lease (state:claimed, owner, TTL)
    Grio->>Pal: Classify risk, model tier, and human-in-loop need
    Pal-->>Grio: Route (local $0 / middle / frontier) + confidence
    loop Up to 3 real retries with escalating feedback
        Grio->>Hugo: Dispatch task in isolated worktree/sandbox
        Hugo->>Eng: LLM call (TRACEPARENT propagated)
        Eng-->>Hugo: Diff + token usage
        Grio->>Caim: Run bounded verify recipes + counterfactual baseline
        alt Deterministic verify fails
            Caim-->>Grio: Structured error (1:unit/lint, 2:integ/ratchet, 3:E2E)
        else Deterministic verify passes
            Grio->>Saci: Qualitative Judge (arch, clarity, cohesion, trade-offs)
            Saci-->>Grio: Verdict + confidence (escalate System-2 if unsure)
        end
    end
    alt Exhausted 3 retries or high-risk/ambiguous
        Grio-->>Owner: Async escalation (needs-owner; block after 7d)
    else Verified + judged PASS
        Grio-->>GH: Open PR + PR Artifacts pinned to SHA + run_record/1
    end
```

## 3. Pruning Direction (from Existing Code)

- Remove tracked `.storage/orchestrator/state.db{-shm,-wal}` from git immediately and
  enforce `.gitignore`.
- Replace duplicated local `schemas/` copies with canonical references to `quilombo`.
- Prune unverified stubs and align `grio` extension hooks (`:tool_defs` / `:tool_execute`)
  so `hugo` stays strictly decoupled and minimal.
