# Conversational voice architecture

## Decision

Codex App Server remains the only agent, conversation authority, tool runner,
and source of task status. Cloud speech services may transcribe audio or render
approved text as audio, but they do not decide what to say or call tools.

The production pipeline is deliberately chained:

```text
local wake/VAD -> streaming STT -> Codex App Server -> narration policy
               -> streaming TTS -> speaker
```

OpenAI recommends this chained shape when extending an existing text agent and
when intermediate text, policy checks, and approvals must remain visible. A
full Realtime speech-to-speech agent is not used as the responder because it
would introduce a second dialogue and tool authority beside Codex.

Reference: [OpenAI voice-agent architectures](https://developers.openai.com/api/docs/guides/voice-agents).

## Frozen component choices

| Concern | Initial production choice | Fallback or experiment |
| --- | --- | --- |
| Audio ownership | One `AVAudioEngine` in `AudioCoordinator` | None; providers consume or produce frames through this owner |
| Echo cancellation | Apple voice-processing I/O before full-duplex barge-in | Half-duplex mode if the active device cannot support it |
| Wake phrase | Local detector; no ambient audio leaves the Mac before wake | Global shortcut and visible microphone button |
| Current STT | Apple on-device recognition | Always retained for offline/private operation |
| Cloud STT pilot | Deepgram Flux `/v2/listen` | OpenAI `gpt-realtime-whisper` for streaming transcripts |
| Agent | Codex App Server | No fallback agent |
| Natural TTS pilot | OpenAI `gpt-4o-mini-tts`, beginning with `marin` and `cedar` | Apple local speech; ElevenLabs and Deepgram Aura-2 A/B tests |
| Interruption | Immediate local playback flush plus a generation ID | Provider cancellation is advisory and follows local cancellation |
| Secrets | Short-lived client credentials from a trusted broker | Developer-only key in macOS Keychain; never source or logs |

OpenAI's Speech API supports streamed output, controllable delivery, and 13
built-in voices; its current guide recommends `marin` or `cedar` for quality.
PCM output is 24 kHz, signed 16-bit little-endian audio and avoids a compressed
audio decode stage.

References: [OpenAI text to speech](https://developers.openai.com/api/docs/guides/text-to-speech) and
[OpenAI streaming transcription](https://developers.openai.com/api/docs/guides/realtime-transcription).

## Why `turn/started` is silent

`turn/started` proves that Codex accepted a turn, but contains no useful
semantic information. Speaking the same acknowledgement on every turn makes a
greeting sound procedural and can occupy the narration throttle before a more
meaningful command, file, or connector event arrives.

The UI still changes to the working state. Speech is reserved for:

- safe Codex commentary;
- concrete command, file, and connector milestones;
- approval and user-input requests;
- verified failure or interruption;
- the canonical final answer.

A short nonverbal dispatch earcon may later acknowledge long-latency turns.

## Turn-taking contract

1. The wake phrase or shortcut engages a bounded conversation session.
2. Partial transcripts update the UI and are inspected locally for strict
   control phrases such as `Stop` and `Go to sleep`.
3. Only a completed utterance becomes Codex input.
4. With no active Codex turn, the utterance starts a turn. During an active
   turn, it steers that exact turn. `Stop` uses `turn/interrupt`.
5. New human speech stops playback immediately, increments the speech
   generation, and discards every late audio chunk from an older generation.
6. The microphone remains active during Codex work. With full duplex enabled,
   Apple voice processing removes speaker audio from microphone input.
7. An interrupted task is described as stopped only after App Server reports
   `turn/completed` with `status: interrupted`.

Deepgram Flux is the leading cloud STT experiment because it exposes
`StartOfTurn`, `EndOfTurn`, and optional `EagerEndOfTurn` / `TurnResumed`
events. Start with ordinary `EndOfTurn`; speculative eager turns are enabled
only after cancellation and duplicate-turn tests pass.

Reference: [Deepgram Flux quickstart](https://developers.deepgram.com/docs/flux/quickstart).

## Delivery phases

### Phase A — conversational policy

- Keep `turn/started` silent.
- Preserve meaningful event-grounded progress.
- Give approvals and final answers priority over narration throttling.
- Use an earcon, not a canned sentence, for nonverbal acknowledgement.

Exit: greetings speak only the real Codex answer, while coding and connector
turns still expose useful verified progress.

### Phase B — natural TTS

- Extract a `SpeechSynthesisProvider` boundary from `AudioCoordinator`.
- Add OpenAI streamed PCM synthesis with Apple speech as immediate fallback.
- Add voice, speaking-style, speed, and cloud-speech controls.
- Never place an API key in source, preferences, traces, or the app bundle.

Exit: the same Codex answer can be switched between Apple and OpenAI output,
stopped locally at any point, with no conversation-state regression.

Implementation status (2026-07-21): the provider switch, streamed 24 kHz PCM
playback, selectable OpenAI voices, Keychain credential boundary, pre-audio
Apple fallback, generation-based cancellation, and playback-drain watchdog are
implemented. Automated tests cover request encoding, text limits, voice names,
and adversarial PCM chunk boundaries. The credentialed on-device acceptance
matrix remains the exit gate.

### Phase C — full-duplex interruption

- Enable Apple voice-processing I/O while the engine is stopped.
- Keep capture running during TTS.
- Detect credible human speech, flush playback locally, and reject stale audio.
- Route the completed utterance through the existing Stop/steer/new-turn
  decision rather than inventing a second conversation path.

Exit: the user can interrupt spoken output naturally and Codex continues from
the resulting authoritative state.

Implementation status (2026-07-21): an opt-in OpenAI-only path now enables
Apple voice processing while the engine is stopped, preserves the on-device
recognizer during engine-owned PCM playback, and gates passive hypotheses
against the spoken reference. Two sustained, compatible, non-echo hypotheses
are required before local audio stops; only the later final transcript reaches
the existing Stop/steer/new-turn router. An exact local Stop may commit from a
single final recognition result only when it does not resemble current speech.
Short narration and Apple fallback remain half-duplex. Capture ownership is
epoch-bound. Replacing an in-flight narration is also half-duplex so cumulative
Apple recognition text from the old utterance cannot contaminate the new echo
reference. An audio configuration change rearms the same listening purpose
instead of behaving like a silence timeout. Hardware and route-change
acceptance is still required before enabling this by default or beginning
wake-word integration.

### Phase D — turn-aware cloud STT

- Add a provider-neutral streaming transcription interface.
- Pilot Deepgram Flux using ordinary end-of-turn detection.
- Compare against Apple on-device STT and OpenAI streaming transcription with
  the same real microphone recordings.
- Keep local recognition available for offline operation and strict control
  phrases.

Exit: measured endpoint accuracy and latency improve without increasing
duplicate submissions or premature turn endings.

### Phase E — wake phrase and polish

- Add the local `Hey Codex` detector to the existing audio frame fan-out.
- Suppress wake detection during TTS unless echo cancellation is verified.
- Add subtle wake, listening, approval, completion, and failure earcons.
- Add launch-at-login and a compact menu-bar state, both explicitly enabled by
  the user.

Exit: wake, multi-turn dialogue, tool use, interruption, sleep, and fallback
all pass the acceptance script on speakers, headphones, and an external mic.

## Evaluation gates

Measure rather than infer quality from provider marketing:

- wake false accepts and false rejects;
- first partial transcript and confirmed end-of-turn latency;
- premature endpoints, empty commits, and duplicate Codex turns;
- final-text-to-first-audio latency;
- local interruption-to-silence latency;
- stale audio after interruption;
- technical names, file paths, commands, dates, times, and numbers;
- speaker leakage and self-triggering on speakers versus headphones;
- listener preference across OpenAI, ElevenLabs, Deepgram, Azure, and Apple
  using identical Codex text.

No provider is declared “most human” without this blind comparison.

## Credential boundary

For a local developer build, a personally supplied key may be stored in macOS
Keychain and kept out of logs. This is not the distribution architecture.

For testers or production, deploy a small authenticated broker. It holds the
provider keys, returns short-lived Realtime/STT credentials where supported,
and proxies TTS endpoints that do not expose client secrets. Azure Functions
plus Key Vault is the preferred deployment because Azure credits are already
available. The broker logs only status, timing, and throttling metadata—never
audio, transcripts, Codex text, or credentials.
