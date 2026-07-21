# Codex Voice preflight

Recorded on 2026-07-21 in the Build Week workspace.

| Component | Pinned value |
| --- | --- |
| Codex executable | `/Applications/ChatGPT.app/Contents/Resources/codex` |
| Codex CLI | `codex-cli 0.145.0-alpha.27` |
| ChatGPT app bundle | `26.715.61943` (`5628`) |
| macOS | `26.5.2` on Apple Silicon |
| Xcode | `26.6` (`17F113`) |
| Swift | `6.3.3` |
| App Server transport | JSONL over stdio |
| Generated protocol schema | `ProtocolSchemas/codex-0.145.0-alpha.27/` |

The app resolves an absolute Codex executable and validates its version before
starting App Server. It does not depend on a Terminal shell `PATH`.

The installed schema is the implementation contract. In this version,
`approvalPolicy` uses `on-request`, `untrusted`, or `never`; the MVP uses
`on-request` with a `workspace-write` sandbox.

