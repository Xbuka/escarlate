# escarlate

![escarlate logo](logo.jpg)

> "Permita a teu humilde servo lhe dar um conselho?"
> — Griô, *A Arma Escarlate*

Agent runtime and orchestration in Elixir.

Book 1 of *A Arma Escarlate* by Renata Ventura. Hugo discovers he is a
wizard and learns magic by making mistakes. The agent learns the same way:
from its own traces.

## Setup

```bash
mise install   # installs the pinned tools and the secret-scan Git hook
```

The secret check is shared by every repo of the org: [how it works](https://github.com/Xbuka/quilombo/blob/main/docs/secrets.md).

## Apps

- **hugo** — self-learning agent. Starts simple, grows by failing.
- **grio** — orchestrator (control plane). Runs the model loop, tools,
  trace, state, escalation, and the INTENT→SPEC→TASKS→JUDGE→VERIFIER
  pipeline.

## Status

Work in progress. Vision and naming documented in the agent-harness repo.

## License

Licensed under [Apache-2.0](LICENSE). Redistributions must keep the [NOTICE](NOTICE) credit. `logo.jpg` is not covered.
