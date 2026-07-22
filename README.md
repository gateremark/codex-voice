# Codex Voice

Codex Voice is a native macOS companion for Codex: push-to-talk input, spoken
event-grounded progress, spoken results, explicit approvals, interruption, and
the same Codex apps/plugins already connected on the Mac.

It is a separate App Server client. It does **not** patch the shipped Codex or
ChatGPT app, automate its UI, create a second agent, or call Google APIs
directly.

## Current working baseline

- Native SwiftUI/AppKit macOS application.
- One `AVAudioEngine` owner with strict on-device Apple speech recognition.
- Opt-in on-device “Hey Codex” wake-phrase activation with phrase-only
  acknowledgement and one-shot “Hey Codex, …” commands.
- Optional locally generated focus ambience through that same audio engine;
  it is turn-gated, speech/listening-aware, and disabled by default.
- Streamed OpenAI PCM speech (`gpt-4o-mini-tts`) with selectable voices.
- Local `AVSpeechSynthesizer` fallback and half-duplex barge-in.
- OpenAI credentials stored only in the encrypted macOS login Keychain.
- Opt-in, echo-processed natural interruption during OpenAI playback.
- Global hold-to-talk shortcut: Control-Option-Space.
- Codex App Server over JSONL/stdio with the required initialization handshake.
- Existing Codex authentication through the installed runtime.
- One persisted App Server conversation per canonical workspace, explicit new
  conversations, turns, same-turn steering, interruption, `app/list`, and
  exact-ID approval responses.
- Workspace-scoped coding turns and read-only connected-app turns.
- An exact sandbox-root/conversation card plus event-proven working-directory,
  elapsed-time, safe command, file-change, connector, and failure status.
- Deterministic narration derived from authoritative App Server events.
- Visible Voice Trace linking every spoken sentence to its source event.
- A live Google Calendar connector proof with a redacted protocol trace.

The first hard gates have passed on the development Mac:

```text
Codex runtime -> initialize -> account/read -> thread/start -> turn/start
             -> item lifecycle -> turn/completed -> spoken final

app/list -> Google Calendar mention -> mcpToolCall completed
         -> turn/completed
```

## Architecture

```mermaid
flowchart LR
    Mic["Microphone"] --> Audio["AudioCoordinator\nAVAudioEngine"]
    Audio --> STT["Apple on-device STT"]
    STT --> Coordinator["Conversation coordinator"]
    Coordinator --> Server["Codex App Server\nJSONL over stdio"]
    Server --> Agent["Codex + apps/plugins/MCP"]
    Server --> Reducer["EventReducer"]
    Reducer --> Policy["NarrationPolicy"]
    Policy --> TTS["Speech output\nOpenAI streamed PCM or Apple fallback"]
    TTS --> Audio
    Server --> WorkPolicy["Turn-aware working-audio policy"]
    WorkPolicy --> Ambience["Local procedural focus ambience"]
    Ambience --> Audio
    Policy --> Trace["Voice Trace UI"]
```

Codex is the only task and tool authority. Speech components only convert
audio to text or approved narration text to audio.

## Requirements

- macOS 14 or newer.
- Xcode/Swift toolchain capable of Swift tools version 6.0.
- An installed, authenticated Codex runtime. The current schema pin is
  `codex-cli 0.145.0-alpha.27` at
  `/Applications/ChatGPT.app/Contents/Resources/codex`.
- Microphone and Speech Recognition permission for voice input.

No OpenAI API key is required for the local Apple voice. The optional natural
voice requires an OpenAI Platform API key with access to `gpt-4o-mini-tts`.
Enter it only in the app's Voice Settings; it is stored in Keychain and is
never written to preferences, source, the app bundle, or Voice Trace.

No custom Google OAuth implementation, Azure resource, Node runtime, database,
or backend is required for the local MVP.

## Build and run

```bash
swift test
./Scripts/build-app.sh debug
open ./build/CodexVoice.app
```

Enable **Hands-free**, leave Codex Voice running while the Mac is awake, then
say “Hey Codex.” After “I’m listening,” speak the command without repeating
the wake phrase. “Hey Codex, what workspace are we using?” also works as one
utterance. Say “Go to sleep” to return to dormant wake monitoring. Wake and
command transcription stay on-device; ambient nonmatches never reach Codex.
The listener cannot run after the app quits, macOS sleeps, or the laptop lid
is closed.

To enable the optional natural voice:

1. Open Voice Settings from the waveform/person button in the header.
2. Select **OpenAI natural voice** and choose a voice (`Marin` is the default).
3. Paste an OpenAI Platform project API key into the secure field and choose
   **Save and use**. Do not paste the key into a Codex prompt or terminal.
4. Choose **Test voice**. The status card reports streaming, success, or the
   privacy-safe reason that Apple fallback was used.
5. After basic playback succeeds, optionally enable **Natural interruption
   (experimental)**. It initializes Apple voice processing when Hands-free
   next wakes; the microphone remains active during longer OpenAI replies.
   Short replies intentionally stay half-duplex because they finish before a
   reliable echo-versus-human decision is useful.

The same settings window also offers **Focus ambience while Codex works**.
This is an original procedural pad generated entirely on-device—there is no
music service, licensed song, or extra API. It starts 900 ms after an
authoritative `turn/started`, ducks for narration, human speech, unsafe
listening routes, and approvals, and is immediately unscheduled by Stop or a
terminal turn event.

For speech output, only the approved text to be spoken is sent to OpenAI. Live
microphone transcription remains on-device in this build. The natural voice is
AI-generated.

The app validates the installed Codex version against the generated schemas.
To test a different executable without relying on shell `PATH`:

```bash
CODEXVOICE_CODEX_PATH=/absolute/path/to/codex \
  ./build/CodexVoice.app/Contents/MacOS/CodexVoice
```

`CODEXVOICE_WORKSPACE=/absolute/project/path` can set the initial workspace.
The app remembers folders selected in its workspace picker.

## Workspace and conversation semantics

- **Sandbox root** is the folder selected by the app. Every coding turn sends
  that exact path as `cwd` and its writable root.
- A request such as “create `web-test` as a new project” may create a child
  folder inside that root; it does not silently grant the app a different
  workspace. Event-proven child working directories appear separately with a
  user-controlled **Work here** action.
- Ordinary prompts are new turns in the same App Server conversation. Speech
  during an active turn uses steering on that turn.
- Reconnect and app relaunch resume the saved conversation for the selected
  workspace. **New conversation** is the only normal action that intentionally
  replaces it. Different workspace roots keep independent conversation IDs.
- The visible message list is a compact local view of recent turns; Codex's
  actual context comes from the resumed App Server thread.

Activity labels use a narrow allowlist (`npm run build`, Swift tests, and
similar families). Raw commands, arguments, environment values, terminal
output, connector arguments/results, and file paths never enter this status
surface. A failed command remains visible as a milestone even when Codex fixes
the issue and the overall turn later completes.

## Text-only and connector probes

The CLI probe is useful before granting microphone permission:

```bash
swift run codexvoice-probe --list-apps
```

A privacy-safe Calendar execution proof can be run with:

```bash
swift run codexvoice-probe \
  --app "Google Calendar" \
  --prompt "Use Google Calendar to query an empty test interval. Do not reveal event details." \
  --trace Docs/Preflight/calendar-connector.private.jsonl
```

Private traces are ignored. The checked-in evidence was separately redacted to
remove arguments, results, command content, reasoning content, signed URLs,
account identity, and the home-directory username.

## Safety model

- Coding turns use `on-request` approvals and `workspaceWrite` limited to the
  selected root. Network access is off by default.
- Calendar reads use a read-only sandbox and an explicit `app://<id>` mention
  returned by `app/list`.
- Approval buttons answer the exact JSON-RPC request ID; there is no global
  “approval granted” flag.
- “Stop” silences TTS locally, sends `turn/interrupt`, and only announces that
  the task stopped after `turn/completed` reports `interrupted`.
- Reasoning text, raw terminal output, diffs, secrets, and connector results
  are never sent directly to TTS.

## Azure: optional, not on the critical path

Azure AI Foundry is not required because Codex already owns reasoning, tools,
plugins, approvals, and the final answer. If Apple speech quality or locale
coverage is insufficient, the clean upgrade is **classic Azure AI Speech** as
an opt-in STT/TTS provider behind the existing audio interfaces.

A developer experiment needs one Azure Speech resource, its region/endpoint,
and a key stored outside source. A distributed build needs an authenticated
Azure Function or Container App token broker, managed identity, Key Vault,
rate limiting, and content-free telemetry. A reusable Azure key must never be
embedded in the Mac app.

Azure Voice Live or Azure OpenAI Realtime are not the initial architecture:
both introduce another generative voice-agent loop and would compete with
Codex for conversation and tool authority.

## Documentation

- [Complete stack and phased delivery](Docs/TECH_STACK.md)
- [Conversational voice quality architecture](Docs/VOICE_QUALITY.md)
- [Pinned runtime preflight](Docs/Preflight/runtime.md)
- [Redacted Calendar connector proof](Docs/Preflight/calendar-connector.jsonl)
- [Generated protocol schemas](ProtocolSchemas/codex-0.145.0-alpha.27/)

## Near-term roadmap

1. Manually exercise microphone permission, real push-to-talk, device changes,
   sleep/wake, and interruption on the target Mac.
2. Run a credentialed latency/fallback matrix for the new OpenAI streamed TTS
   path on speakers and headphones.
3. Complete the built-in-speaker, headphones, route-change, and false-echo
   acceptance matrix for the opt-in full-duplex barge-in implementation.
4. Pilot turn-aware STT and A/B natural voices using recorded Codex responses.
5. Add concise branded earcons and complete the focus-ambience hardware-route
   acceptance matrix.
6. Expand recorded approval fixtures and App Server transport tests.
7. Add Developer ID signing/notarization for distribution.

## Build Week collaboration

Codex was used to review the competition and current protocol documentation,
inspect the installed runtime/schema, build the native client and UI, create
tests, run live App Server and Calendar proofs, and perform launch-level UI
verification. Before submission, the repository must also include the final
`/feedback` Session ID and the public demo video/test instructions required by
the competition rules.
