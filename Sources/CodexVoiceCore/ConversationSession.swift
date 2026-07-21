import Foundation

/// Why command recognition is active inside an awake voice session.
public enum ListeningPurpose: String, Equatable, Sendable {
    case initialCommand
    case correction
    case followUp
}

/// Voice-session state. Agent execution and physical audio playback remain
/// orthogonal and are supplied to the reducer as events.
public enum ConversationPhase: Equatable, Sendable {
    case dormant
    case engaged
    case listening(ListeningPurpose)
    case coolingDown
}

public enum ConversationNarrationKind: Equatable, Sendable {
    case progress
    case approval
    case terminal
}

/// Whether AppModel can address a Codex turn at the moment an utterance ends.
public enum ConversationTurnAvailability: Equatable, Sendable {
    case idle
    case starting
    case active
}

/// Intent classification happens outside this deterministic reducer. In
/// particular, sleep and stop remain distinct even while a turn is running.
public enum ConversationUserIntent: Equatable, Sendable {
    case utterance(String)
    case sleep
    case stop
}

public enum ConversationSessionEvent: Equatable, Sendable {
    /// Wake word, global shortcut, or an equivalent explicit activation.
    case activate(requiresEchoCooldown: Bool)
    case agentPhaseChanged(AgentPhase)
    case userIntent(
        ConversationUserIntent,
        turnAvailability: ConversationTurnAvailability
    )
    case narrationRequested(ConversationNarrationKind)
    /// The adapter may yield an open listener only when it has observed no
    /// user transcript. This preserves capture priority without leaving a
    /// terminal response deferred behind timer-free correction listening.
    case yieldListeningForNarration(ConversationNarrationKind)
    /// Passive recognition has confirmed human speech during the narration
    /// that owns this epoch. Recognition remains open for the correction.
    case bargeInCommitted(speechEpoch: UInt64)
    case speechFinished(epoch: UInt64)
    case cooldownElapsed(epoch: UInt64)
    case listeningTimedOut(epoch: UInt64)
    /// The audio graph was invalidated while this epoch owned capture. Unlike
    /// a no-speech timeout, the same listening purpose must be rearmed.
    case audioCaptureInterrupted(epoch: UInt64)
}

/// Side effects for AppModel to interpret. Timer and callback effects carry
/// the session epoch that must be supplied with their completion event.
public enum ConversationSessionEffect: Equatable, Sendable {
    case cancelSessionTimer
    case cancelRecognition
    case stopSpeech
    case suspendWakeMonitoring
    case resumeWakeMonitoring

    case beginListening(ListeningPurpose, epoch: UInt64)
    /// A passive listener survived playback and now belongs to a new session
    /// epoch. The adapter updates ownership without opening a second capture.
    case adoptExistingListening(ListeningPurpose, epoch: UInt64)
    case scheduleListeningTimeout(ListeningPurpose, epoch: UInt64)
    case scheduleEchoCooldown(epoch: UInt64)

    case speakNarration(epoch: UInt64)
    case dropNarration
    case deferNarration

    case startTurn(String)
    case steerActiveTurn(String)
    case queueUtteranceUntilTurnStarts(String)
    case holdUtteranceUntilApprovalResolves(String)
    case interruptActiveTurn
    case interruptWhenTurnStarts
}

public struct ConversationSessionState: Equatable, Sendable {
    public fileprivate(set) var phase: ConversationPhase
    public fileprivate(set) var epoch: UInt64
    public fileprivate(set) var agentPhase: AgentPhase

    /// Identifies the narration whose completion may advance this session.
    public fileprivate(set) var speechEpoch: UInt64?

    /// A terminal narration opens a follow-up window after the echo cooldown.
    public fileprivate(set) var resumeAfterCooldown: ListeningPurpose?

    public init(
        phase: ConversationPhase = .dormant,
        epoch: UInt64 = 0,
        agentPhase: AgentPhase = .idle,
        speechEpoch: UInt64? = nil,
        resumeAfterCooldown: ListeningPurpose? = nil
    ) {
        self.phase = phase
        self.epoch = epoch
        self.agentPhase = agentPhase
        self.speechEpoch = speechEpoch
        self.resumeAfterCooldown = resumeAfterCooldown
    }
}

/// Pure reducer for wake-to-sleep voice-session behavior.
///
/// It owns no timers, audio resources, or Codex client. Replaying the same
/// state and event always produces the same state and ordered effects.
public struct ConversationSessionReducer: Sendable {
    public private(set) var state: ConversationSessionState

    public init(state: ConversationSessionState = ConversationSessionState()) {
        self.state = state
    }

    @discardableResult
    public mutating func reduce(
        _ event: ConversationSessionEvent
    ) -> [ConversationSessionEffect] {
        switch event {
        case let .activate(requiresEchoCooldown):
            return activate(requiresEchoCooldown: requiresEchoCooldown)

        case let .agentPhaseChanged(agentPhase):
            return changeAgentPhase(to: agentPhase)

        case let .userIntent(intent, turnAvailability):
            return handleUserIntent(intent, turnAvailability: turnAvailability)

        case let .narrationRequested(kind):
            return requestNarration(kind)

        case let .yieldListeningForNarration(kind):
            return yieldListeningForNarration(kind)

        case let .bargeInCommitted(speechEpoch):
            return commitBargeIn(speechEpoch: speechEpoch)

        case let .speechFinished(epoch):
            return finishSpeech(epoch: epoch)

        case let .cooldownElapsed(epoch):
            return finishCooldown(epoch: epoch)

        case let .listeningTimedOut(epoch):
            return handleListeningTimeout(epoch: epoch)

        case let .audioCaptureInterrupted(epoch):
            return recoverInterruptedCapture(epoch: epoch)
        }
    }

    private mutating func activate(
        requiresEchoCooldown: Bool
    ) -> [ConversationSessionEffect] {
        let purpose: ListeningPurpose = state.agentPhase.keepsConversationAwake
            ? .correction
            : .initialCommand
        let epoch = advanceEpoch()

        var effects: [ConversationSessionEffect] = [
            .cancelSessionTimer,
            .stopSpeech,
            .cancelRecognition,
            .suspendWakeMonitoring
        ]

        if requiresEchoCooldown {
            state.phase = .coolingDown
            state.resumeAfterCooldown = purpose
            effects.append(.scheduleEchoCooldown(epoch: epoch))
        } else {
            state.phase = .listening(purpose)
            effects.append(contentsOf: listeningEffects(purpose: purpose, epoch: epoch))
        }
        return effects
    }

    private mutating func changeAgentPhase(
        to agentPhase: AgentPhase
    ) -> [ConversationSessionEffect] {
        state.agentPhase = agentPhase

        // Once an awake session starts work, keep a correction channel open.
        // A narration already in flight owns the next transition instead.
        if agentPhase == .working,
           state.phase == .engaged,
           state.speechEpoch == nil {
            let epoch = advanceEpoch()
            state.phase = .listening(.correction)
            return [
                .cancelSessionTimer,
                .cancelRecognition,
                .suspendWakeMonitoring
            ] + listeningEffects(purpose: .correction, epoch: epoch)
        }

        // A turn starting by another path invalidates a terminal follow-up
        // window. Explicitly dormant sessions stay dormant and silent.
        if agentPhase.keepsConversationAwake,
           case let .listening(purpose) = state.phase,
           purpose != .correction {
            let epoch = advanceEpoch()
            state.phase = .listening(.correction)
            return [
                .cancelSessionTimer,
                .cancelRecognition,
                .suspendWakeMonitoring
            ] + listeningEffects(purpose: .correction, epoch: epoch)
        }
        return []
    }

    private mutating func handleUserIntent(
        _ intent: ConversationUserIntent,
        turnAvailability: ConversationTurnAvailability
    ) -> [ConversationSessionEffect] {
        switch intent {
        case .sleep:
            _ = advanceEpoch()
            state.phase = .dormant
            return [
                .cancelSessionTimer,
                .cancelRecognition,
                .stopSpeech,
                .resumeWakeMonitoring
            ]

        case .stop:
            let purpose: ListeningPurpose =
                turnAvailability == .idle && !state.agentPhase.keepsConversationAwake
                ? .followUp
                : .correction
            let listeningEpoch = advanceEpoch()
            state.phase = .listening(purpose)
            var effects: [ConversationSessionEffect] = [
                .cancelSessionTimer,
                .cancelRecognition,
                .stopSpeech,
                .suspendWakeMonitoring
            ]
            effects.append(contentsOf: listeningEffects(
                purpose: purpose,
                epoch: listeningEpoch
            ))
            switch turnAvailability {
            case .active:
                effects.append(.interruptActiveTurn)
            case .starting:
                effects.append(.interruptWhenTurnStarts)
            case .idle:
                break
            }
            return effects

        case let .utterance(rawText):
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [] }

            _ = advanceEpoch()
            state.phase = .engaged
            var effects: [ConversationSessionEffect] = [
                .cancelSessionTimer,
                .cancelRecognition
            ]

            if state.agentPhase == .awaitingApproval {
                effects.append(.holdUtteranceUntilApprovalResolves(text))
                // Voice never grants an approval, but an awake session must
                // keep hearing safety commands such as Stop or Go to sleep.
                state.phase = .listening(.correction)
                effects.append(.suspendWakeMonitoring)
                effects.append(contentsOf: listeningEffects(
                    purpose: .correction,
                    epoch: state.epoch
                ))
                return effects
            }

            if state.agentPhase.isTerminal {
                effects.append(.startTurn(text))
                effects.append(.resumeWakeMonitoring)
                return effects
            }

            switch turnAvailability {
            case .active:
                effects.append(.steerActiveTurn(text))
                state.phase = .listening(.correction)
                effects.append(.suspendWakeMonitoring)
                effects.append(contentsOf: listeningEffects(
                    purpose: .correction,
                    epoch: state.epoch
                ))
            case .starting:
                effects.append(.queueUtteranceUntilTurnStarts(text))
                effects.append(.resumeWakeMonitoring)
            case .idle where state.agentPhase == .working:
                effects.append(.queueUtteranceUntilTurnStarts(text))
                effects.append(.resumeWakeMonitoring)
            case .idle:
                effects.append(.startTurn(text))
                effects.append(.resumeWakeMonitoring)
            }
            return effects
        }
    }

    private mutating func requestNarration(
        _ kind: ConversationNarrationKind
    ) -> [ConversationSessionEffect] {
        switch state.phase {
        case .dormant:
            return [.dropNarration]

        case .listening:
            return kind == .progress ? [.dropNarration] : [.deferNarration]

        case .coolingDown:
            return kind == .progress ? [.dropNarration] : [.deferNarration]

        case .engaged:
            if state.speechEpoch != nil {
                switch kind {
                case .progress:
                    return [.dropNarration]
                case .approval:
                    return [.deferNarration]
                case .terminal:
                    break
                }
            }

            let epoch = advanceEpoch()
            state.speechEpoch = epoch
            state.resumeAfterCooldown = kind == .terminal ? .followUp : nil
            return [
                .cancelSessionTimer,
                .cancelRecognition,
                .suspendWakeMonitoring,
                .speakNarration(epoch: epoch)
            ]
        }
    }

    private mutating func yieldListeningForNarration(
        _ kind: ConversationNarrationKind
    ) -> [ConversationSessionEffect] {
        guard case .listening = state.phase else {
            return requestNarration(kind)
        }

        let epoch = advanceEpoch()
        state.phase = .engaged
        state.speechEpoch = epoch
        state.resumeAfterCooldown = kind == .terminal ? .followUp : nil
        return [
            .cancelSessionTimer,
            .cancelRecognition,
            .suspendWakeMonitoring,
            .speakNarration(epoch: epoch)
        ]
    }

    private mutating func finishSpeech(
        epoch: UInt64
    ) -> [ConversationSessionEffect] {
        guard epoch == state.epoch, state.speechEpoch == epoch else { return [] }

        let resumePurpose = state.resumeAfterCooldown
        let cooldownEpoch = advanceEpoch()
        state.phase = .coolingDown
        state.resumeAfterCooldown = resumePurpose
        return [
            .cancelSessionTimer,
            .scheduleEchoCooldown(epoch: cooldownEpoch)
        ]
    }

    private mutating func commitBargeIn(
        speechEpoch: UInt64
    ) -> [ConversationSessionEffect] {
        guard speechEpoch == state.epoch,
              state.speechEpoch == speechEpoch
        else { return [] }

        let purpose: ListeningPurpose = state.agentPhase.keepsConversationAwake
            ? .correction
            : .followUp
        _ = advanceEpoch()
        state.phase = .listening(purpose)

        // Passive recognition already owns the microphone. In particular,
        // do not tear it down or insert an echo cooldown after real speech.
        return [
            .cancelSessionTimer,
            .adoptExistingListening(purpose, epoch: state.epoch),
            .stopSpeech
        ]
    }

    private mutating func finishCooldown(
        epoch: UInt64
    ) -> [ConversationSessionEffect] {
        guard epoch == state.epoch, state.phase == .coolingDown else { return [] }

        let purpose = state.resumeAfterCooldown
        let listeningEpoch = advanceEpoch()

        guard let purpose else {
            if state.agentPhase.keepsConversationAwake {
                state.phase = .listening(.correction)
                return [.suspendWakeMonitoring]
                    + listeningEffects(purpose: .correction, epoch: listeningEpoch)
            }
            state.phase = .engaged
            return [.resumeWakeMonitoring]
        }

        // A terminal follow-up must never arm a sleep-capable listener after
        // a new task has begun or while an approval is pending.
        if state.agentPhase.keepsConversationAwake, purpose != .correction {
            state.phase = .listening(.correction)
            return [.suspendWakeMonitoring]
                + listeningEffects(purpose: .correction, epoch: listeningEpoch)
        }

        state.phase = .listening(purpose)
        return listeningEffects(purpose: purpose, epoch: listeningEpoch)
    }

    private mutating func handleListeningTimeout(
        epoch: UInt64
    ) -> [ConversationSessionEffect] {
        guard epoch == state.epoch,
              case let .listening(purpose) = state.phase
        else { return [] }

        let nextEpoch = advanceEpoch()
        if purpose == .correction || state.agentPhase.keepsConversationAwake {
            state.phase = .listening(.correction)
            return [
                .cancelSessionTimer,
                .cancelRecognition,
                .suspendWakeMonitoring
            ] + listeningEffects(purpose: .correction, epoch: nextEpoch)
        }

        state.phase = .dormant
        return [
            .cancelSessionTimer,
            .cancelRecognition,
            .resumeWakeMonitoring
        ]
    }

    private mutating func recoverInterruptedCapture(
        epoch: UInt64
    ) -> [ConversationSessionEffect] {
        guard epoch == state.epoch,
              case let .listening(purpose) = state.phase
        else { return [] }

        let nextEpoch = advanceEpoch()
        state.phase = .listening(purpose)
        return [
            .cancelSessionTimer,
            .cancelRecognition,
            .suspendWakeMonitoring
        ] + listeningEffects(purpose: purpose, epoch: nextEpoch)
    }

    /// Correction listening intentionally has no no-speech timer. It remains
    /// available throughout active work and approval waits until an explicit
    /// user action, narration handoff, or agent transition replaces it.
    private func listeningEffects(
        purpose: ListeningPurpose,
        epoch: UInt64
    ) -> [ConversationSessionEffect] {
        var effects: [ConversationSessionEffect] = [
            .beginListening(purpose, epoch: epoch)
        ]
        if purpose != .correction {
            effects.append(.scheduleListeningTimeout(purpose, epoch: epoch))
        }
        return effects
    }

    @discardableResult
    private mutating func advanceEpoch() -> UInt64 {
        state.epoch &+= 1
        state.speechEpoch = nil
        state.resumeAfterCooldown = nil
        return state.epoch
    }
}

private extension AgentPhase {
    var keepsConversationAwake: Bool {
        self == .working || self == .awaitingApproval
    }

    var isTerminal: Bool {
        self == .completed || self == .interrupted || self == .failed
    }
}
