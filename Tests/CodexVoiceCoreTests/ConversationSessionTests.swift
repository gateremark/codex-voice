import XCTest
@testable import CodexVoiceCore

final class ConversationSessionTests: XCTestCase {
    func testDormantActivationStartsInitialListening() {
        var reducer = ConversationSessionReducer()

        let effects = reducer.reduce(.activate(requiresEchoCooldown: false))

        XCTAssertEqual(reducer.state.phase, .listening(.initialCommand))
        XCTAssertEqual(reducer.state.epoch, 1)
        XCTAssertTrue(effects.contains(.stopSpeech))
        XCTAssertTrue(effects.contains(.suspendWakeMonitoring))
        XCTAssertTrue(effects.contains(.beginListening(.initialCommand, epoch: 1)))
        XCTAssertTrue(
            effects.contains(.scheduleListeningTimeout(.initialCommand, epoch: 1))
        )
    }

    func testCorrectionHasNoTimerAndDefensiveTimeoutRearmsListening() {
        var reducer = ConversationSessionReducer()
        reducer.reduce(.agentPhaseChanged(.working))
        let activationEffects = reducer.reduce(.activate(requiresEchoCooldown: false))

        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertFalse(activationEffects.hasListeningTimeout)
        let listeningEpoch = reducer.state.epoch
        let effects = reducer.reduce(.listeningTimedOut(epoch: listeningEpoch))

        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertEqual(reducer.state.epoch, listeningEpoch + 1)
        XCTAssertTrue(effects.contains(.cancelRecognition))
        XCTAssertTrue(
            effects.contains(.beginListening(.correction, epoch: listeningEpoch + 1))
        )
        XCTAssertFalse(effects.hasListeningTimeout)
        XCTAssertFalse(effects.contains(.resumeWakeMonitoring))
    }

    func testListeningTimeoutCannotSleepWhileWorkingOrAwaitingApproval() {
        for agentPhase in [AgentPhase.working, .awaitingApproval] {
            var reducer = ConversationSessionReducer(state: ConversationSessionState(
                phase: .listening(.followUp),
                epoch: 7,
                agentPhase: agentPhase
            ))

            let effects = reducer.reduce(.listeningTimedOut(epoch: 7))

            XCTAssertEqual(reducer.state.phase, .listening(.correction))
            XCTAssertTrue(
                effects.contains(.beginListening(.correction, epoch: 8))
            )
            XCTAssertFalse(effects.hasListeningTimeout)
            XCTAssertFalse(effects.contains(.resumeWakeMonitoring))
        }
    }

    func testAgentEnteringWorkingFromEngagedStartsCorrectionListening() {
        var reducer = engagedReducer(agentPhase: .idle)

        let effects = reducer.reduce(.agentPhaseChanged(.working))

        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertEqual(reducer.state.epoch, 1)
        XCTAssertTrue(effects.contains(.beginListening(.correction, epoch: 1)))
        XCTAssertTrue(effects.contains(.suspendWakeMonitoring))
        XCTAssertFalse(effects.hasListeningTimeout)
    }

    func testTerminalNarrationOpensFollowUpOnlyAfterSpeechAndCooldown() throws {
        var reducer = engagedReducer(agentPhase: .completed)

        let narrationEffects = reducer.reduce(.narrationRequested(.terminal))
        let speechEpoch = try XCTUnwrap(narrationEffects.speechEpoch)
        XCTAssertEqual(reducer.state.phase, .engaged)
        XCTAssertEqual(reducer.state.resumeAfterCooldown, .followUp)

        let speechEffects = reducer.reduce(.speechFinished(epoch: speechEpoch))
        let cooldownEpoch = try XCTUnwrap(speechEffects.cooldownEpoch)
        XCTAssertEqual(reducer.state.phase, .coolingDown)

        let cooldownEffects = reducer.reduce(.cooldownElapsed(epoch: cooldownEpoch))
        let listeningEpoch = reducer.state.epoch
        XCTAssertEqual(reducer.state.phase, .listening(.followUp))
        XCTAssertTrue(
            cooldownEffects.contains(.beginListening(.followUp, epoch: listeningEpoch))
        )
        XCTAssertTrue(
            cooldownEffects.contains(.scheduleListeningTimeout(.followUp, epoch: listeningEpoch))
        )
    }

    func testTerminalFollowUpSilenceSleepsWhenAgentIsTerminal() throws {
        var reducer = engagedReducer(agentPhase: .completed)
        let speechEpoch = try XCTUnwrap(
            reducer.reduce(.narrationRequested(.terminal)).speechEpoch
        )
        let cooldownEpoch = try XCTUnwrap(
            reducer.reduce(.speechFinished(epoch: speechEpoch)).cooldownEpoch
        )
        reducer.reduce(.cooldownElapsed(epoch: cooldownEpoch))

        let followUpEpoch = reducer.state.epoch
        reducer.reduce(.listeningTimedOut(epoch: followUpEpoch))

        XCTAssertEqual(reducer.state.phase, .dormant)
    }

    func testStaleCooldownCannotReopenMicrophoneAfterExplicitSleep() throws {
        var reducer = ConversationSessionReducer()
        let activationEffects = reducer.reduce(.activate(requiresEchoCooldown: true))
        let staleEpoch = try XCTUnwrap(activationEffects.cooldownEpoch)

        let sleepEffects = reducer.reduce(
            .userIntent(.sleep, turnAvailability: .idle)
        )
        XCTAssertEqual(reducer.state.phase, .dormant)
        XCTAssertFalse(sleepEffects.contains(.interruptActiveTurn))

        let staleEffects = reducer.reduce(.cooldownElapsed(epoch: staleEpoch))
        XCTAssertTrue(staleEffects.isEmpty)
        XCTAssertEqual(reducer.state.phase, .dormant)
    }

    func testStopInterruptsButSleepNeverInterruptsActiveTurn() {
        var sleepingReducer = engagedReducer(agentPhase: .working)
        let sleepEffects = sleepingReducer.reduce(
            .userIntent(.sleep, turnAvailability: .active)
        )
        XCTAssertEqual(sleepingReducer.state.phase, .dormant)
        XCTAssertFalse(sleepEffects.contains(.interruptActiveTurn))
        XCTAssertTrue(sleepEffects.contains(.stopSpeech))

        var stoppingReducer = engagedReducer(agentPhase: .working)
        let stopEffects = stoppingReducer.reduce(
            .userIntent(.stop, turnAvailability: .active)
        )
        XCTAssertEqual(stoppingReducer.state.phase, .listening(.correction))
        XCTAssertTrue(stopEffects.contains(.interruptActiveTurn))
        XCTAssertTrue(stopEffects.contains(.cancelRecognition))
        XCTAssertTrue(stopEffects.contains(.stopSpeech))
        XCTAssertTrue(
            stopEffects.contains(
                .beginListening(.correction, epoch: stoppingReducer.state.epoch)
            )
        )

        var startingReducer = engagedReducer(agentPhase: .working)
        let startingEffects = startingReducer.reduce(
            .userIntent(.stop, turnAvailability: .starting)
        )
        XCTAssertTrue(startingEffects.contains(.interruptWhenTurnStarts))
    }

    func testUserCaptureOutranksProgressAndTerminalNarration() {
        var reducer = ConversationSessionReducer()
        reducer.reduce(.activate(requiresEchoCooldown: false))
        let originalState = reducer.state

        XCTAssertEqual(reducer.reduce(.narrationRequested(.progress)), [.dropNarration])
        XCTAssertEqual(reducer.state, originalState)
        XCTAssertEqual(reducer.reduce(.narrationRequested(.terminal)), [.deferNarration])
        XCTAssertEqual(reducer.state, originalState)
    }

    func testEmptyCorrectionListenerCanYieldToTerminalNarration() throws {
        var reducer = engagedReducer(agentPhase: .working)
        reducer.reduce(.agentPhaseChanged(.working))
        XCTAssertEqual(reducer.state.phase, .listening(.correction))

        reducer.reduce(.agentPhaseChanged(.completed))
        let effects = reducer.reduce(.yieldListeningForNarration(.terminal))
        let speechEpoch = try XCTUnwrap(effects.speechEpoch)

        XCTAssertEqual(reducer.state.phase, .engaged)
        XCTAssertEqual(reducer.state.resumeAfterCooldown, .followUp)
        XCTAssertEqual(reducer.state.speechEpoch, speechEpoch)
        XCTAssertTrue(effects.contains(.cancelRecognition))
        XCTAssertTrue(effects.contains(.speakNarration(epoch: speechEpoch)))
    }

    func testBargeInDuringActiveWorkStopsSpeechWithoutRestartingRecognition() throws {
        var reducer = engagedReducer(agentPhase: .working)
        let speechEpoch = try XCTUnwrap(
            reducer.reduce(.narrationRequested(.progress)).speechEpoch
        )

        let effects = reducer.reduce(.bargeInCommitted(speechEpoch: speechEpoch))

        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertEqual(reducer.state.epoch, speechEpoch + 1)
        XCTAssertNil(reducer.state.speechEpoch)
        XCTAssertEqual(effects, [
            .cancelSessionTimer,
            .adoptExistingListening(.correction, epoch: speechEpoch + 1),
            .stopSpeech
        ])
        XCTAssertFalse(effects.contains(.cancelRecognition))
        XCTAssertFalse(effects.hasEchoCooldown)
    }

    func testBargeInAfterTerminalSpeechMovesDirectlyToFollowUp() throws {
        var reducer = engagedReducer(agentPhase: .completed)
        let speechEpoch = try XCTUnwrap(
            reducer.reduce(.narrationRequested(.terminal)).speechEpoch
        )

        let effects = reducer.reduce(.bargeInCommitted(speechEpoch: speechEpoch))

        XCTAssertEqual(reducer.state.phase, .listening(.followUp))
        XCTAssertNil(reducer.state.speechEpoch)
        XCTAssertNil(reducer.state.resumeAfterCooldown)
        XCTAssertEqual(effects, [
            .cancelSessionTimer,
            .adoptExistingListening(.followUp, epoch: speechEpoch + 1),
            .stopSpeech
        ])
        XCTAssertFalse(effects.contains(.cancelRecognition))
        XCTAssertFalse(effects.hasEchoCooldown)
        XCTAssertFalse(effects.hasListeningTimeout)
    }

    func testStaleBargeInCannotStopNewSpeechOrChangeSession() throws {
        var reducer = engagedReducer(agentPhase: .working)
        let staleSpeechEpoch = try XCTUnwrap(
            reducer.reduce(.narrationRequested(.progress)).speechEpoch
        )
        reducer.reduce(.activate(requiresEchoCooldown: false))
        let stateBeforeStaleEvent = reducer.state

        let effects = reducer.reduce(
            .bargeInCommitted(speechEpoch: staleSpeechEpoch)
        )

        XCTAssertTrue(effects.isEmpty)
        XCTAssertEqual(reducer.state, stateBeforeStaleEvent)
    }

    func testStopDuringTerminalBargeInRearmsFollowUpListening() throws {
        var reducer = engagedReducer(agentPhase: .completed)
        let speechEpoch = try XCTUnwrap(
            reducer.reduce(.narrationRequested(.terminal)).speechEpoch
        )
        reducer.reduce(.bargeInCommitted(speechEpoch: speechEpoch))

        let effects = reducer.reduce(
            .userIntent(.stop, turnAvailability: .idle)
        )

        XCTAssertEqual(reducer.state.phase, .listening(.followUp))
        XCTAssertTrue(effects.contains(.cancelRecognition))
        XCTAssertTrue(effects.contains(.stopSpeech))
        XCTAssertTrue(effects.contains(
            .beginListening(.followUp, epoch: reducer.state.epoch)
        ))
        XCTAssertTrue(effects.hasListeningTimeout)
        XCTAssertFalse(effects.contains(.interruptActiveTurn))
    }

    func testAudioCaptureInterruptionRearmsEveryListeningPurpose() {
        for purpose in [
            ListeningPurpose.initialCommand,
            .correction,
            .followUp
        ] {
            var reducer = ConversationSessionReducer(state: ConversationSessionState(
                phase: .listening(purpose),
                epoch: 17,
                agentPhase: purpose == .correction ? .working : .completed
            ))

            let effects = reducer.reduce(.audioCaptureInterrupted(epoch: 17))

            XCTAssertEqual(reducer.state.phase, .listening(purpose))
            XCTAssertEqual(reducer.state.epoch, 18)
            XCTAssertTrue(effects.contains(.cancelRecognition))
            XCTAssertTrue(effects.contains(.beginListening(purpose, epoch: 18)))
            XCTAssertEqual(effects.hasListeningTimeout, purpose != .correction)
            XCTAssertTrue(
                reducer.reduce(.audioCaptureInterrupted(epoch: 17)).isEmpty
            )
        }
    }

    func testStaleAudioCaptureInterruptionCannotWakeDormantSession() {
        var reducer = ConversationSessionReducer()
        reducer.reduce(.activate(requiresEchoCooldown: false))
        let staleEpoch = reducer.state.epoch
        reducer.reduce(.userIntent(.sleep, turnAvailability: .idle))

        XCTAssertTrue(
            reducer.reduce(.audioCaptureInterrupted(epoch: staleEpoch)).isEmpty
        )
        XCTAssertEqual(reducer.state.phase, .dormant)
    }

    func testReplacingProgressWithTerminalIgnoresOldSpeechCompletion() throws {
        var reducer = engagedReducer(agentPhase: .working)
        let oldSpeechEpoch = try XCTUnwrap(
            reducer.reduce(.narrationRequested(.progress)).speechEpoch
        )
        reducer.reduce(.agentPhaseChanged(.completed))
        let terminalEffects = reducer.reduce(.narrationRequested(.terminal))
        let terminalSpeechEpoch = try XCTUnwrap(terminalEffects.speechEpoch)

        XCTAssertTrue(
            reducer.reduce(.speechFinished(epoch: oldSpeechEpoch)).isEmpty
        )
        XCTAssertEqual(reducer.state.speechEpoch, terminalSpeechEpoch)
        XCTAssertEqual(reducer.state.epoch, terminalSpeechEpoch)
    }

    func testProgressSpeechRearmsTimerFreeCorrectionListening() throws {
        var reducer = engagedReducer(agentPhase: .working)
        let speechEpoch = try XCTUnwrap(
            reducer.reduce(.narrationRequested(.progress)).speechEpoch
        )
        let cooldownEpoch = try XCTUnwrap(
            reducer.reduce(.speechFinished(epoch: speechEpoch)).cooldownEpoch
        )

        let effects = reducer.reduce(.cooldownElapsed(epoch: cooldownEpoch))

        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertTrue(
            effects.contains(.beginListening(.correction, epoch: reducer.state.epoch))
        )
        XCTAssertFalse(effects.hasListeningTimeout)
        XCTAssertFalse(effects.contains(.resumeWakeMonitoring))
    }

    func testTurnDispatchGapQueuesCorrectionAndTerminalRaceStartsNewTurn() {
        var dispatchingReducer = engagedReducer(agentPhase: .working)
        let queuedEffects = dispatchingReducer.reduce(
            .userIntent(.utterance("make it dark"), turnAvailability: .starting)
        )
        XCTAssertTrue(
            queuedEffects.contains(.queueUtteranceUntilTurnStarts("make it dark"))
        )
        XCTAssertFalse(queuedEffects.contains(.startTurn("make it dark")))

        var terminalReducer = engagedReducer(agentPhase: .completed)
        let newTurnEffects = terminalReducer.reduce(
            .userIntent(.utterance("now add pricing"), turnAvailability: .active)
        )
        XCTAssertTrue(newTurnEffects.contains(.startTurn("now add pricing")))
        XCTAssertFalse(newTurnEffects.contains(.steerActiveTurn("now add pricing")))
    }

    func testSteeredUtteranceImmediatelyRearmsCorrectionListening() {
        var reducer = engagedReducer(agentPhase: .working)

        let effects = reducer.reduce(
            .userIntent(.utterance("make the hero smaller"), turnAvailability: .active)
        )

        XCTAssertTrue(effects.contains(.steerActiveTurn("make the hero smaller")))
        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertTrue(
            effects.contains(.beginListening(.correction, epoch: reducer.state.epoch))
        )
        XCTAssertTrue(effects.contains(.suspendWakeMonitoring))
        XCTAssertFalse(effects.hasListeningTimeout)
        XCTAssertFalse(effects.contains(.resumeWakeMonitoring))
    }

    func testApprovalHoldsOrdinaryUtteranceButStillAllowsStop() {
        var reducer = engagedReducer(agentPhase: .awaitingApproval)
        let utteranceEffects = reducer.reduce(
            .userIntent(.utterance("yes"), turnAvailability: .active)
        )
        XCTAssertTrue(
            utteranceEffects.contains(.holdUtteranceUntilApprovalResolves("yes"))
        )
        XCTAssertFalse(utteranceEffects.contains(.steerActiveTurn("yes")))
        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertTrue(
            utteranceEffects.contains(
                .beginListening(.correction, epoch: reducer.state.epoch)
            )
        )
        XCTAssertFalse(utteranceEffects.hasListeningTimeout)

        let stopEffects = reducer.reduce(
            .userIntent(.stop, turnAvailability: .active)
        )
        XCTAssertTrue(stopEffects.contains(.interruptActiveTurn))
    }

    func testNewTurnInvalidatesAnOpenTerminalFollowUpWindow() {
        var reducer = ConversationSessionReducer(state: ConversationSessionState(
            phase: .listening(.followUp),
            epoch: 11,
            agentPhase: .completed
        ))

        let effects = reducer.reduce(.agentPhaseChanged(.working))

        XCTAssertEqual(reducer.state.phase, .listening(.correction))
        XCTAssertEqual(reducer.state.epoch, 12)
        XCTAssertTrue(effects.contains(.cancelRecognition))
        XCTAssertTrue(effects.contains(.beginListening(.correction, epoch: 12)))
        XCTAssertFalse(effects.hasListeningTimeout)
        XCTAssertFalse(effects.contains(.resumeWakeMonitoring))
        XCTAssertTrue(reducer.reduce(.listeningTimedOut(epoch: 11)).isEmpty)
    }

    private func engagedReducer(
        agentPhase: AgentPhase
    ) -> ConversationSessionReducer {
        ConversationSessionReducer(state: ConversationSessionState(
            phase: .engaged,
            agentPhase: agentPhase
        ))
    }
}

private extension Array where Element == ConversationSessionEffect {
    var speechEpoch: UInt64? {
        for effect in self {
            if case let .speakNarration(epoch) = effect { return epoch }
        }
        return nil
    }

    var cooldownEpoch: UInt64? {
        for effect in self {
            if case let .scheduleEchoCooldown(epoch) = effect { return epoch }
        }
        return nil
    }

    var hasListeningTimeout: Bool {
        contains { effect in
            if case .scheduleListeningTimeout = effect { return true }
            return false
        }
    }

    var hasEchoCooldown: Bool {
        contains { effect in
            if case .scheduleEchoCooldown = effect { return true }
            return false
        }
    }
}
