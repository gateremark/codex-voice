# Voice acceptance evidence

Validated manually on the demo Mac against the pinned Codex App Server runtime
on 2026-07-21.

## Passed

- Microphone and Speech Recognition permissions were granted.
- A spoken utterance was transcribed locally, automatically finalized after
  silence, submitted to Codex, rendered in the UI, and spoken by local TTS.
- A harmless active `sleep 300` command was interrupted by saying `Stop`.
  The UI did not announce success until App Server emitted
  `turn/completed` with status `interrupted`.
- A harmless active `sleep 60` turn was steered with a correction. App Server
  accepted the correction on the existing turn and the final response changed
  from `ORIGINAL` to `STEERING OK`.

## Hands-free acceptance gate

Before wake activation is enabled by default, the conversation session must
prove all of the following:

1. Wake activation starts exactly one initial-command listener.
2. A correction during an active turn uses `turn/steer` with that turn's ID.
3. Stop cancels capture and speech locally, emits exactly one interrupt, and
   waits for authoritative interruption before announcing success.
4. No idle timer can put the session to sleep while Codex is working or an
   approval is pending.
5. Terminal TTS completion plus an echo cooldown starts exactly one follow-up
   listener on the same thread.
6. User capture outranks progress narration; a progress event cannot cancel a
   spoken correction.
7. Stale timers and TTS callbacks cannot reopen the microphone after an
   explicit sleep command.
8. Voice cannot approve a command, file change, credential, or connector
   action; approvals remain bound to visible controls and exact request IDs.

## Natural-voice acceptance gate

Implemented and verified without a credential:

- Speech requests serialize only documented fields; credentials exist only in
  the `Authorization` header and encrypted macOS Keychain storage.
- PCM is treated as 24 kHz mono signed 16-bit little-endian data and remains
  lossless across arbitrary network chunk boundaries, including one-byte
  chunks.
- HTTP completion is distinct from playback completion; speech ends only after
  every scheduled buffer reports `.dataPlayedBack`.
- Local cancellation invalidates the speech generation before stopping the
  player, so stale network and playback callbacks cannot revive old audio.
- Apple speech fallback is allowed before any cloud audio starts, but never
  replays a message after partial cloud playback.
- Explicit JSON and text responses are rejected before they can be interpreted
  as PCM, and a drain watchdog prevents a missing playback callback from
  permanently blocking Hands-free.

Live credentialed checks passed on the demo Mac:

- A project API key was accepted through Voice Settings and reported as stored
  in Keychain without appearing in Voice Trace.
- `Marin` spoke both the test phrase and a real Codex final response; the user
  confirmed the voice quality and the UI returned to ready.

Manual checks still required on the demo Mac:

1. Relaunch after saving the key and confirm Keychain restores availability.
2. Start a longer answer and interrupt it locally; no stale audio may resume.
3. Complete a normal hands-free turn; the follow-up microphone must reopen
   only after streamed playback and the echo cooldown finish.
4. Temporarily use an invalid key and verify Apple fallback begins before any
   cloud audio, without speaking the answer twice.

## Passive barge-in acceptance gate

The implementation is opt-in until all of these pass:

1. Built-in speakers and microphone at high output volume never submit the
   assistant's spoken text as user input.
2. Saying “Actually, summarize that in two sentences” during a long response
   stops local playback, submits one follow-up, and never resumes stale audio.
3. Saying “Stop” during active work stops audio first, requests exactly one
   interruption, and waits for App Server's terminal interrupted status.
4. Switching between built-in audio and headphones abandons partial speech
   safely, does not crash, and starts a fresh recognizer with the new format.
5. Sleeping Hands-free stops the engine and clears the macOS microphone
   indicator; waking prepares voice processing before capture resumes.
6. If voice processing cannot start on an audio route, the app reports that
   limitation and retains explicit button/shortcut interruption.
7. A short reply remains half-duplex and cannot self-submit a segmented or
   near-match recognition hypothesis.
8. A terminal answer replacing progress speech cancels the cumulative passive
   recognizer, stays half-duplex for that handoff, and opens one clean listener
   after completion.
