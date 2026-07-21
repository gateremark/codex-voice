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

