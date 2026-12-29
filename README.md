# cc-codex-triage

Claude Code plugin for persistent, named conversations with OpenAI Codex CLI.
It keeps named threads and exact-candidate required approval, with bounded
review loops and long-review handoff. General research/debate also work outside Git. Requires Python 3.8+ and Codex CLI.
Ask/research/plan/review/reply/debate support bounded calls from an authorized owning workflow.

**Breaking change.** `/review`, `/plan`, `/thread` and `/reply` now run read-only by default,
even in a previously writable session. Only `/thread --write` enables edits for one message.
Run checks that need writes in the owning workflow. Use a separate thread for required review.

## Install

```text
/plugin marketplace add clicktronix/cc-codex-triage
/plugin install cc-codex-triage@cc-codex-triage
```

Use commands through the namespace, for example:

```text
/cc-codex-triage:review review this branch for correctness
/cc-codex-triage:plan --lens pre-mortem wiki/PLANS/change.md
/cc-codex-triage:ask --thread feature-x how is retry state represented?
/cc-codex-triage:research --thread job-recovery compare recovery approaches using current docs and this repository
/cc-codex-triage:thread --write billing Fix the rounding example in docs/billing.md
```

The available commands are `/ask`, `/research`, `/review`, `/plan`, `/reply`, `/debate`,
`/thread`, `/thread-list`, `/thread-new`, and `/status`. See the
[plugin README](plugins/cc-codex-triage/README.md) for contracts and state.

## Repository layout

```text
plugins/cc-codex-triage/
  .claude-plugin/plugin.json
  commands/
  hooks/            # threads-pane mod: register.tsx, parse.ts, register.test.tsx
  skills/codex-triage/
  scripts/
  types/            # the mod's $.state contract
tests/
  driver-regression.sh
  review-contract-regression.sh
  manifest-lint.sh
  product-integrity.py
  run.sh
  scenarios/
wiki/ARCHIVE/PLANS/   # completed plans
```

The scenario files are historical prompt evidence. Deterministic shell tests
cover the product routes and required gate.

## Development

```bash
bash tests/run.sh
```

`run.sh` needs the `claude` CLI: it runs `claude plugin validate --strict` and
`claude plugin test` on the mod. To type-check the mod, load it once with
`claude --plugin-dir plugins/cc-codex-triage` (Claude Code then lays its types and a
`tsconfig.json` beside it, both ignored by Git) and run
`bunx -p typescript@5.9.3 tsc -p plugins/cc-codex-triage`. TypeScript before 5.9 stops
on the depth of the engine's types.

This repository intentionally packages a Claude Code plugin only. Codex CLI is
the callee, not the host.

## License

MIT.
