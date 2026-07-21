# Codex Voice technical stack

Status: implementation baseline  
Last reviewed: 2026-07-21

## Implementation status on the target Mac

- Phase 0 is complete, including `account/read`, a real completed App Server
  turn, `app/list`, and a completed Google Calendar MCP call.
- The Phase 1 code path is implemented: native UI, one audio owner, strict
  on-device push-to-talk recognition, local TTS, and a global shortcut. The
  OS permission prompts and a spoken utterance still require manual testing.
- The core of Phase 2 is also implemented: deterministic event reduction,
  Voice Trace, basic approvals, same-turn steering, authoritative Stop, and a
  connected-app demo. Wake activation, follow-up-window behavior, earcons,
  and broader device/sleep testing remain.
- Azure has not been provisioned because it is not needed to prove the product.

Codex Voice is a native macOS companion that adds wake, speech input, spoken
progress, and spoken results to Codex. It is a separate App Server client; it
does not patch, inject into, or automate the shipped Codex or ChatGPT user
interface.

## Frozen decisions

| Decision | Consequence |
| --- | --- |
| Codex App Server is the sole agent and tool authority. | The voice layer submits user text to Codex and renders Codex events. It never calls plugins, MCP servers, shells, or files directly. |
| The default speech path is Apple-native. | The core product can work without an Azure account, Azure SDK, or cloud speech dependency. |
| Wake-word detection stays on the Mac. | Ambient room audio must not cross a network boundary before a local wake or explicit push-to-talk action. |
| Progress speech is event-grounded. | Speak deterministic, user-facing summaries of observable App Server events; never expose or invent private chain-of-thought. |
| Classic Azure Speech is an optional provider. | Azure may replace STT and/or TTS without becoming an agent or changing the Codex control plane. |
| Production Azure access uses a token broker. | A distributable Mac app never contains a reusable Azure Speech key. |
| Azure Voice Live and Azure OpenAI Realtime are not initial control-plane components. | They combine speech with another generative agent loop, which would compete with Codex for dialogue and tool authority. |

The central invariant is:

> Only a Codex App Server turn may decide, perform, approve, or report the
> result of an agentic task. Speech providers only convert audio to text or
> approved text to audio.

## System architecture

```mermaid
flowchart LR
    Mic["Microphone"] --> Wake["Local wake / push-to-talk"]
    Wake --> STT["SpeechRecognitionProvider"]
    STT --> Router["Conversation coordinator"]
    Router --> AppServer["Codex App Server\nJSONL over stdio"]
    AppServer --> Codex["Codex agent + apps/plugins/MCP"]
    AppServer --> Events["Event normalizer"]
    Events --> Policy["Narration and approval policy"]
    Policy --> TTS["SpeechSynthesisProvider"]
    TTS --> Speaker["Speaker"]
    Events --> UI["Menu-bar / compact activity UI"]
    Broker["Optional Azure token broker"] -. short-lived token .-> STT
    Broker -. short-lived token .-> TTS
```

There are three trust boundaries:

1. **Local voice boundary:** microphone capture, wake detection, audio routing,
   Apple STT/TTS, state, and user-visible controls.
2. **Codex boundary:** the local App Server process, authenticated Codex
   session, sandbox, approvals, threads, turns, tools, and connected apps.
3. **Optional Azure boundary:** post-wake audio sent for STT, narration text
   sent for TTS, and a production service that issues short-lived credentials.

The voice UI must show which boundary is active: muted, locally listening,
cloud speech active, Codex working, awaiting approval, speaking, or failed.

## End-to-end turn

1. The app locates an absolute Codex executable and checks its version. The
   current baseline is `codex-cli 0.145.0-alpha.27`, with matching schemas in
   `ProtocolSchemas/codex-0.145.0-alpha.27/`.
2. `AppServerClient` starts `codex app-server --listen stdio://`. The client
   sends one `initialize` request and then `initialized`, with
   `experimentalApi` disabled.
3. The app starts or resumes a Codex thread for the selected workspace. The
   task default is `approvalPolicy: on-request` and a `workspace-write`
   sandbox restricted to explicit writable roots. Read-only tasks should use a
   read-only turn.
4. The app remains muted, push-to-talk ready, or locally wake-armed. A small
   in-memory pre-roll is permitted for wake accuracy, but it is never written
   to disk or uploaded before activation.
5. After local wake or push-to-talk, the selected STT provider streams partial
   text to the UI. Only a final transcript is submitted to Codex.
6. If no turn is active, the coordinator uses `turn/start`. If a turn is
   active and steering is appropriate, it uses `turn/steer`. “Stop,” mute, and
   emergency cancellation are handled locally first and call
   `turn/interrupt`; they are not dependent on another model interpreting the
   command.
7. App Server notifications update the activity UI and a deterministic
   narration policy. Useful inputs include `turn/started`, `item/started`,
   `item/completed`, plan/tool progress, server requests, `turn/completed`, and
   `error`.
8. Approval requests pause normal narration, stop the thinking sound, and
   present an explicit visible confirmation. The app may announce the request
   by voice, but the initial product must not auto-approve a destructive or
   sensitive action from an ambient “yes.”
9. On `turn/completed`, the final `agentMessage` is canonical. Short answers
   can be spoken in full; long or code-heavy answers should speak a concise
   safe summary while keeping the exact response visible.
10. The app opens a bounded follow-up window, then returns to the armed or idle
    state. A sleeping, logged-out, closed-lid, or terminated Mac cannot listen.

The [official Codex App Server documentation](https://learn.chatgpt.com/docs/app-server.md)
defines this JSON-RPC lifecycle, its stdio JSONL transport, the initialization
handshake, threads, turns, items, streaming events, and approvals. The
[App Server source](https://github.com/openai/codex/tree/main/codex-rs/app-server)
is part of the open-source Codex repository. App Server is still described as
an experimental interface, so version pinning and protocol fixtures are release
requirements.

## Runtime and component requirements

### Native macOS host

- macOS 14 or newer, matching the current Swift package declaration.
- SwiftUI for settings and compact status surfaces; AppKit where menu-bar,
  focus, or window behavior requires it.
- Swift structured concurrency for the voice state machine and App Server
  streams. No audio or process I/O may block the main actor.
- `OSLog` for structured local diagnostics.
- `ServiceManagement.SMAppService` only when launch-at-login is enabled by the
  user. See Apple’s [`SMAppService`](https://developer.apple.com/documentation/servicemanagement/smappservice)
  documentation.
- A push-to-talk control remains available even when wake-word support is
  enabled or unavailable.

The primary state progression is:

```text
idle -> armed -> listening -> transcribing -> submitting -> working
     -> awaitingApproval | speaking -> followUp -> armed
```

Mute, provider failure, App Server failure, and interruption are explicit
transitions. They must cancel capture, recognition, pending speech, and thinking
audio idempotently.

### Apple speech provider: default

The default implementation uses only system frameworks:

- [`AVAudioEngine`](https://developer.apple.com/documentation/avfaudio/avaudioengine)
  for microphone capture and audio routing.
- Apple’s [`Speech`](https://developer.apple.com/documentation/speech)
  framework and `SFSpeechRecognizer` for transcription.
- Set
  [`requiresOnDeviceRecognition`](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition)
  when the chosen locale supports on-device recognition. If it is unavailable,
  do not silently switch ambient audio to a network recognizer; tell the user
  and offer push-to-talk/typing or the explicitly enabled Azure provider.
- [`AVSpeechSynthesizer`](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer)
  for local speech output.

The wake detector is a separate local component from command STT. It must expose
confidence, cooldown, false-trigger suppression, and cancellation. If a robust
“Hey Codex” detector is not ready, the product ships with push-to-talk instead
of using cloud always-listening.

### Speech provider contracts

Providers must be replaceable independently:

```swift
protocol SpeechRecognitionProvider {
    func start(configuration: RecognitionConfiguration) async throws
    func stop() async
    func cancel() async
    var events: AsyncStream<RecognitionEvent> { get }
}

protocol SpeechSynthesisProvider {
    func speak(_ utterance: NarrationUtterance) async throws
    func cancel() async
    var events: AsyncStream<SynthesisEvent> { get }
}
```

Recognition events distinguish partial, final, no-match, canceled, and failed
results. Synthesis events distinguish queued, first-audio, completed, canceled,
and failed. Provider-specific SDK objects do not escape these adapters.

### Codex bridge

The current `CodexVoiceCore` vertical slice already provides:

- absolute runtime discovery with `CODEXVOICE_CODEX_PATH` override;
- exact runtime-version inspection;
- local process management and JSONL framing;
- request/response correlation;
- thread start/resume, turn start/steer/interrupt, and app listing;
- structured notification, server-request, stderr, and wire streams;
- final turn outcome reduction.

Production work builds on this bridge rather than controlling the Codex app UI.
Keep stdio local; do not expose an unauthenticated App Server WebSocket. Raw
wire records contain prompts, tool output, and connector data and are sensitive.

### Event-grounded narrator

The narrator is a policy engine, not an agent. It maps normalized events to a
small set of speech intents such as acknowledged, inspecting, running command,
editing, testing, waiting for approval, completed, interrupted, or failed.

Requirements:

- Coalesce repetitive tool events and apply a minimum interval between progress
  utterances.
- Never read raw shell commands, source code, secrets, full email bodies, or
  untrusted tool output aloud without an explicit user request.
- Never turn hidden `reasoningTextDelta` content into speech. A documented
  user-facing reasoning summary may be narrated only after redaction and
  throttling.
- The final App Server message, not a separately generated paraphrase, remains
  the source of truth.
- Local thinking audio begins only after microphone capture has stopped, is
  ducked beneath TTS, pauses for approvals, and stops on completion, error, or
  interruption. This avoids acoustic feedback and false wakes.

### Plugins and connected apps

Calendar, email, GitHub, and other app access remains inside Codex. The voice
layer can use `app/list` to display availability but does not hold connector
tokens or call connector APIs. A request such as “What meetings do I have
today?” follows the same Codex thread, tool, approval, and result path as typed
input.

## Optional classic Azure Speech provider

Azure is a post-MVP quality and locale option, not a prerequisite. Microsoft
explicitly supports the Speech SDK in Swift on macOS; Swift shares the
Objective-C client library. The native package supports Intel and ARM Macs and
can be added as the `MicrosoftCognitiveServicesSpeech-macOS` CocoaPod or the
downloadable `MicrosoftCognitiveServicesSpeech.xcframework`. For this SwiftPM
repository, the XCFramework is the least disruptive integration path. See the
[SDK platform matrix](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-sdk)
and [macOS Swift setup](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/quickstarts/setup-platform).

Use the latest compatible SDK rather than copying the older version in the
setup snippet; Microsoft lists Speech SDK 1.50 as the May 2026 release in the
[release notes](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/releasenotes).

The adapter should provide:

- `SPXSpeechRecognizer` partial, final, cancellation, and continuous-recognition
  events. One-shot mode is suitable for short commands; continuous mode is
  suitable for a deliberate follow-up session. See Microsoft’s
  [real-time recognition guide](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/how-to-recognize-speech).
- Runtime phrase lists for repository, package, filename, and technical terms
  where the selected locale supports them. Phrase lists require no model
  training and should remain below Microsoft’s documented 500-phrase guidance.
  See [phrase-list accuracy guidance](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/improve-accuracy-phrase-list).
- Standard neural TTS, streamed from the first audio chunk. Preconnect after a
  wake and reuse the synthesizer to avoid repeated WebSocket setup. See
  [Microsoft’s synthesis latency guidance](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/how-to-lower-speech-synthesis-latency).
- Immediate Apple fallback for offline state, timeout, authentication failure,
  throttling, or service cancellation.

`en-KE` transcription and Kenyan voices such as `en-KE-AsiliaNeural` and
`en-KE-ChilembaNeural` are listed in Microsoft’s
[language and voice table](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/language-support).
The current table does not list phrase-list support for `en-KE`, while it does
for `en-US` and `en-ZA`; test real project vocabulary across those locales.

### Azure development resources

The minimum developer setup is:

1. An Azure subscription and resource group.
2. One Azure Speech resource, F0 while quota is sufficient or S0 for paid use.
3. A supported region. Start latency testing with `southafricanorth`, which
   supports real-time transcription and neural TTS, and compare it with
   `westeurope` from the actual Nairobi network. Region proximity is not a
   latency guarantee.
4. The resource endpoint, exact matching region identifier, and a development
   key. Azure keys are region-scoped. Store the key in macOS Keychain or an
   uncommitted developer environment, never in source or the app bundle.
5. Outbound HTTPS/WSS connectivity to the selected Speech endpoint.

Microsoft states that Speech data is processed in the resource’s region. See
the [Azure Speech region matrix](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/regions).
F0 currently includes five audio hours of real-time STT and 0.5 million neural
TTS characters per month; paid STT is metered by audio duration and TTS by
characters. Exact prices vary by region and agreement. See
[Azure Speech pricing](https://azure.microsoft.com/en-us/pricing/details/speech/).

### Azure production resources and token broker

A production Azure deployment adds:

| Resource | Requirement |
| --- | --- |
| Azure Speech | S0 resource in the selected data region, with a stable custom subdomain if a resource-specific token endpoint is used. |
| Azure Key Vault | Stores the rotatable Speech resource key; no desktop client receives it. |
| Azure Function App | HTTPS token endpoint with a system-assigned managed identity. The identity receives read access only to the Speech-key secret. A Container App is an acceptable equivalent. |
| Application Insights / Log Analytics | Broker health, latency, status code, throttling, and token-issuance counts only; never audio, transcripts, narration, tokens, or Speech keys. |
| User/app authentication | The broker must authenticate the Codex Voice installation or signed-in user and enforce per-user rate limits before issuing a token. An unauthenticated public token endpoint is not acceptable. |

The broker exchanges the Speech key for an endpoint-scoped STS bearer token and
returns only `{ token, endpoint, region, expiresAt }` over TLS. Microsoft
documents that these tokens are valid for ten minutes and recommends reusing
one for nine minutes. The Mac keeps the token in memory, refreshes before
expiry, and clears it when cloud speech is disabled. See the
[Speech REST authentication reference](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/rest-text-to-speech).

For an Entra-based alternative, configure a Speech custom domain and assign
`Cognitive Services Speech User` or `Cognitive Services Speech Contributor` at
the narrowest resource scope. Custom-domain creation is irreversible for that
resource. See [Speech Microsoft Entra authentication](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/how-to-configure-azure-ad-auth).

Private Link is not part of the desktop MVP because a private endpoint requires
private DNS and VNet/VPN reachability from the Mac. It is an enterprise option
for managed devices. See [Speech private endpoints](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-services-private-link).

### Why Voice Live and Realtime are rejected initially

[Azure Voice Live](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/voice-live)
combines STT, generative AI, TTS, VAD, interruption, and function calling. Its
SDK currently supports C#, Python, Java, and JavaScript/TypeScript, but not
Swift. A native implementation would require a raw WebSocket client or a
sidecar. See the [Voice Live SDK matrix](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/voice-live-sdk).
Its WebRTC transport is public preview without an SLA and is not recommended by
Microsoft for production. See [Voice Live WebRTC](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/voice-live-webrtc).

[Azure OpenAI Realtime](https://learn.microsoft.com/en-us/azure/foundry/openai/how-to/realtime-audio)
similarly creates a speech-to-speech agent that can reason and call tools and
requires a Foundry resource plus a realtime model deployment. Either option
would create a second dialogue/tool loop beside Codex. They may be researched
later for audio transport quality, but they do not own tasks, plugins,
approvals, narration truth, or conversation state in this architecture.

Microsoft’s custom keyword service also is not the initial Mac wake foundation.
Its models run locally, but the documented integration scenarios currently
point to Windows UWP and Android rather than a supported macOS Swift path. See
[Azure keyword recognition](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/keyword-recognition-overview).

## Permissions and operating-system requirements

The app requests permission in context, with a visible explanation and a
non-voice fallback.

| Capability | Requirement |
| --- | --- |
| Microphone | `NSMicrophoneUsageDescription` and the Hardened Runtime `com.apple.security.device.audio-input` entitlement. Apple documents the [purpose string](https://developer.apple.com/documentation/bundleresources/information-property-list/nsmicrophoneusagedescription) and [audio-input entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.audio-input). |
| Apple speech recognition | `NSSpeechRecognitionUsageDescription` and explicit Speech authorization. See Apple’s [speech-recognition purpose string](https://developer.apple.com/documentation/bundleresources/information-property-list/nsspeechrecognitionusagedescription). |
| Network | Outbound access for Codex and, only when enabled, Azure Speech/token broker. |
| Launch at login | User-controlled registration through `SMAppService`; never silently enabled. |
| Accessibility / Input Monitoring | Not required for the App Server design. Add neither permission unless a future, separately reviewed feature genuinely needs it. |

For the prototype, direct Developer ID distribution is a better fit than Mac
App Store packaging because the app launches and communicates with an external
Codex executable. Before external distribution, enable Hardened Runtime, sign
with Developer ID, notarize, staple the ticket, and validate the entire process
tree. Apple’s [notarization guidance](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
is the release authority.

## Security and privacy requirements

- **Local gating:** no cloud provider receives ambient audio before local wake
  or push-to-talk. A prominent mute control and microphone indicator are always
  available.
- **Least agent privilege:** default to `on-request` and workspace-scoped
  writes. The voice layer cannot weaken Codex sandbox or approval policy.
- **Explicit approvals:** show target, operation, and risk before responding to
  App Server approval requests. High-impact approvals require visible user
  action in the initial release.
- **Runtime integrity:** use the absolute resolved executable, record its
  version, and compare it with the generated schema version. Do not rely on a
  Terminal shell `PATH` as the primary runtime contract.
- **No UI injection:** do not use Accessibility scripting, private macOS APIs,
  process injection, or modification of the Codex app bundle.
- **Secret isolation:** connector credentials stay with Codex. Azure keys stay
  in Key Vault for production. Short-lived Azure bearer tokens remain in
  memory. Never reuse a Codex access token as App Server transport or Azure
  authentication.
- **Content minimization:** redact secrets, tokens, `.env` values, private keys,
  raw command output, and sensitive connector content before TTS or telemetry.
- **Cloud consent:** “Use Azure speech” is explicit and reversible. The UI
  states that post-wake audio and narration text leave the Mac and identifies
  the configured region.
- **No content telemetry by default:** raw audio, transcripts, prompts, source
  code, email/calendar content, raw JSONL, and generated speech are excluded
  from analytics.

Microsoft states that real-time STT audio is processed in Azure server memory,
encrypted in transit, and not stored at rest. For real-time prebuilt TTS,
Microsoft states that input text and output audio are not stored in its logs.
These guarantees do not make the content local; it still crosses the network
and must be treated as sensitive. See Microsoft’s
[STT privacy documentation](https://learn.microsoft.com/en-us/azure/foundry/responsible-ai/speech-service/speech-to-text/data-privacy-security)
and [TTS privacy documentation](https://learn.microsoft.com/en-us/azure/foundry/responsible-ai/speech-service/text-to-speech/data-privacy-security).

## Observability

Use privacy-preserving, structured events with these correlation fields where
available:

```text
appSessionId, provider, threadId, turnId, itemId, speechUtteranceId
```

Local metrics:

- App Server locate/start/initialize duration, process exit, protocol decode
  failures, and runtime/schema mismatch;
- wake accept/reject/cooldown counts and manually labeled false wakes;
- speech authorization state, recognition start, first partial, final, no
  match, cancellation, and provider error;
- final-transcript-to-`turn/start` time and accidental duplicate submissions;
- App Server event-to-narration queue delay, coalesced/dropped utterances, and
  redaction counts;
- TTS queue, first-audio, completion, interruption, and fallback latency;
- approval requested/resolved/expired counts without approval payload content;
- working-audio lifecycle and any capture/playback overlap violation.

Azure-enabled builds additionally record endpoint region, status class, `401`,
`429`, timeout, token refresh, STT duration, and TTS first-byte latency. Token
values and request bodies are never logged. Raw `wireRecords` are local,
explicit-debug-only data and must not be uploaded automatically.

Initial experience targets are project SLOs, not vendor guarantees:

- wake/push-to-talk to visible listening state: P95 under 300 ms;
- local stop/mute to silence: P95 under 250 ms;
- normalized App Server event to local spoken progress: P95 under 750 ms;
- no speech after a completed cancellation transition;
- Azure TTS first-audio target established only after measuring
  `southafricanorth` and fallback behavior on the target network.

## Testing strategy

### Unit tests

- JSONL framing, partial reads, invalid envelopes, request correlation, and
  process termination;
- installed-schema fixtures for every App Server event used by narration;
- conversation and voice state transitions, including repeated cancellation;
- narration coalescing, rate limiting, priority, redaction, and long-answer
  policy;
- provider adapters using fake partial/final/error streams;
- token expiry, refresh, provider fallback, and secret/log sanitization;
- audio-ducking and “never play thinking audio while capturing” policy.

### Contract and integration tests

- Run `swift test` on every change.
- Run `codexvoice-probe` against the pinned runtime for initialize, thread,
  turn, event, and final-message smoke coverage.
- Regenerate App Server schemas for a candidate Codex upgrade and review the
  diff before changing the pin. A release build must fail closed or enter a
  clearly labeled compatibility mode when the runtime is unverified.
- Exercise App Server server requests and approval responses with recorded,
  redacted fixtures before using live destructive actions.
- Test microphone denied/revoked, Speech denied, no on-device recognizer,
  device change, headphones, speaker echo, sleep/wake, and app relaunch.
- For Azure, test correct and wrong region, expired token, offline, DNS/TLS
  failure, `401`, `429`, service cancellation, slow first byte, and Apple
  fallback. Azure integration tests require an explicit secret-bearing test
  environment and never run on untrusted pull requests.

### End-to-end acceptance

1. Start the app with a compatible Codex installation and an authenticated
   local Codex session.
2. Activate by push-to-talk and by local “Hey Codex.”
3. Ask a repository task and hear an acknowledgement, bounded grounded
   progress, and the final result.
4. Ask a connected-app question such as today’s meetings and verify that Codex,
   not the voice layer, invokes the app and supplies the answer.
5. Trigger an approval and verify that execution pauses until explicit visible
   consent.
6. Interrupt while Codex is working and while TTS is speaking; both must stop
   promptly without submitting a duplicate turn.
7. Disable the network or Azure and verify local controls and Apple fallback.
8. Inspect logs and telemetry exports and verify that no audio, transcript,
   connector content, raw App Server payload, or secret is present.

## Delivery phases

### Phase 0 — App Server proof: complete baseline

- Pinned Codex runtime discovery and schema snapshot.
- JSONL-over-stdio client, initialize handshake, thread/turn lifecycle, event
  stream, app listing, interruption, and text-only probe.

Exit: the probe completes a real Codex turn and reports a final message.

### Phase 1 — Apple-local voice vertical slice

- Menu-bar/compact UI, push-to-talk, permissions, `AVAudioEngine`, Apple STT,
  Apple TTS, and the conversation state machine.
- Start with half-duplex audio: capture stops before spoken acknowledgement or
  thinking sound begins.

Exit: spoken request -> real Codex turn -> spoken final response, with no Azure
resources and a functioning stop control.

### Phase 2 — Companion behavior

- Local wake provider, launch-at-login option, follow-up window, event
  normalizer, deterministic progress narration, approval UI, redaction, audio
  ducking, and thinking sound.
- Connected-app demonstration through Codex.

Exit: reliable wake/PTT flow, grounded progress, visible approvals, barge-in,
and privacy acceptance tests.

### Phase 3 — Optional Azure quality provider

- Add the Azure Speech XCFramework behind existing provider contracts.
- Benchmark locales, voices, region latency, phrase lists, partial/final STT,
  streamed TTS, cancellation, and Apple fallback.
- Development key stays in Keychain and Azure remains off by default.

Exit: an opt-in setting independently selects Apple or Azure STT/TTS without
changing Codex behavior or the narration policy.

### Phase 4 — Secure distribution

- Deploy authenticated token broker, Key Vault, managed identity, rate limits,
  and payload-free operational telemetry.
- Enable Hardened Runtime, Developer ID signing, notarization, launch-at-login,
  update strategy, crash recovery, and release compatibility checks.

Exit: no reusable cloud secret ships in the app, the broker survives rotation
and abuse tests, and the notarized app passes a clean-Mac installation test.

### Later research, not committed scope

- Full-duplex echo cancellation and far-field microphone hardware testing.
- Phone or remote-device control; the initial product listens only on the
  awake Mac.
- Azure Voice Live or Azure OpenAI Realtime experiments that preserve Codex as
  the only agent. No experiment may bypass the frozen control-plane invariant.
