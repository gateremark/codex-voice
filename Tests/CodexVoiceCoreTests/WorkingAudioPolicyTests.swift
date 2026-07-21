import XCTest
@testable import CodexVoiceCore

final class WorkingAudioPolicyTests: XCTestCase {
    func testTurnStartsTruthGroundedDelayAndQuickCompletionNeverStartsLoop() throws {
        var policy = enabledPolicy()

        let startEffects = policy.reduce(.turnStarted(id: "turn-1"))
        let token = try XCTUnwrap(startEffects.scheduledStart)
        XCTAssertEqual(token.turnID, "turn-1")
        XCTAssertEqual(token.delayMilliseconds, WorkingAudioPolicy.startDelayMilliseconds)
        XCTAssertEqual(policy.state.playbackState, .stopped)

        XCTAssertEqual(policy.reduce(.turnCompleted(id: "turn-1")), [])
        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: token.turnID,
                generation: token.generation
            )),
            []
        )
        XCTAssertEqual(policy.state.playbackState, .stopped)
    }

    func testMatchingDelayStartsLoopAtConfiguredGain() throws {
        var policy = enabledPolicy(gain: 0.07)
        let token = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-1")).scheduledStart
        )

        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: token.turnID,
                generation: token.generation
            )),
            [.startLoop(
                gain: 0.07,
                fadeMilliseconds: WorkingAudioPolicy.fadeInMilliseconds
            )]
        )
        XCTAssertEqual(policy.state.playbackState, .playing(gain: 0.07))
    }

    func testStaleDelayCannotStartAfterNewTurnWithSameOrDifferentID() throws {
        var policy = enabledPolicy()
        let stale = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-1")).scheduledStart
        )
        let current = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-2")).scheduledStart
        )

        XCTAssertNotEqual(stale.generation, current.generation)
        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: stale.turnID,
                generation: stale.generation
            )),
            []
        )
        XCTAssertEqual(policy.state.activeTurnID, "turn-2")
        XCTAssertEqual(policy.state.playbackState, .stopped)
    }

    func testSpeakingDucksAndRestoresWithoutRestartingLoop() throws {
        var policy = try playingPolicy()

        XCTAssertEqual(
            policy.reduce(.speakingChanged(true)),
            [.fadeTo(gain: 0, durationMilliseconds: WorkingAudioPolicy.duckMilliseconds)]
        )
        XCTAssertEqual(policy.state.playbackState, .ducked)
        XCTAssertEqual(
            policy.reduce(.speakingChanged(false)),
            [.fadeTo(
                gain: WorkingAudioPolicy.defaultGain,
                durationMilliseconds: WorkingAudioPolicy.restoreMilliseconds
            )]
        )
        XCTAssertEqual(
            policy.state.playbackState,
            .playing(gain: WorkingAudioPolicy.defaultGain)
        )
    }

    func testListeningRequiresVoiceProcessingButCanPlayWhenReady() throws {
        var policy = try playingPolicy()

        XCTAssertEqual(
            policy.reduce(.listeningChanged(true)),
            [.fadeTo(gain: 0, durationMilliseconds: WorkingAudioPolicy.duckMilliseconds)]
        )
        XCTAssertEqual(policy.state.playbackState, .ducked)

        XCTAssertEqual(
            policy.reduce(.voiceProcessingChanged(isReady: true)),
            [.fadeTo(
                gain: WorkingAudioPolicy.defaultGain,
                durationMilliseconds: WorkingAudioPolicy.restoreMilliseconds
            )]
        )
        XCTAssertEqual(
            policy.state.playbackState,
            .playing(gain: WorkingAudioPolicy.defaultGain)
        )
    }

    func testDelayCannotStartUnderUnsafeListeningAndStartsWhenVoiceProcessingBecomesReady() throws {
        var policy = enabledPolicy()
        policy.reduce(.listeningChanged(true))
        let token = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-1")).scheduledStart
        )

        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: token.turnID,
                generation: token.generation
            )),
            []
        )
        XCTAssertTrue(policy.state.startDelayElapsed)
        XCTAssertEqual(policy.state.playbackState, .stopped)

        XCTAssertEqual(
            policy.reduce(.voiceProcessingChanged(isReady: true)),
            [.startLoop(
                gain: WorkingAudioPolicy.defaultGain,
                fadeMilliseconds: WorkingAudioPolicy.fadeInMilliseconds
            )]
        )
    }

    func testSpeakingAcrossDelayStartsOnlyAfterSpeechFinishes() throws {
        var policy = enabledPolicy()
        policy.reduce(.speakingChanged(true))
        let token = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-1")).scheduledStart
        )
        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: token.turnID,
                generation: token.generation
            )),
            []
        )

        XCTAssertEqual(
            policy.reduce(.speakingChanged(false)),
            [.startLoop(
                gain: WorkingAudioPolicy.defaultGain,
                fadeMilliseconds: WorkingAudioPolicy.fadeInMilliseconds
            )]
        )
    }

    func testVoiceProcessingReadinessDoesNotOverrideHumanSpeech() throws {
        var policy = try playingPolicy()
        policy.reduce(.listeningChanged(true))
        policy.reduce(.humanSpeechChanged(true))

        XCTAssertEqual(policy.reduce(.voiceProcessingChanged(isReady: true)), [])
        XCTAssertEqual(policy.state.playbackState, .ducked)

        XCTAssertEqual(
            policy.reduce(.humanSpeechChanged(false)),
            [.fadeTo(
                gain: WorkingAudioPolicy.defaultGain,
                durationMilliseconds: WorkingAudioPolicy.restoreMilliseconds
            )]
        )
    }

    func testApprovalDucksUntilResolved() throws {
        var policy = try playingPolicy()

        XCTAssertEqual(
            policy.reduce(.approvalChanged(true)),
            [.fadeTo(gain: 0, durationMilliseconds: WorkingAudioPolicy.duckMilliseconds)]
        )
        XCTAssertEqual(policy.reduce(.speakingChanged(false)), [])
        XCTAssertEqual(
            policy.reduce(.approvalChanged(false)),
            [.fadeTo(
                gain: WorkingAudioPolicy.defaultGain,
                durationMilliseconds: WorkingAudioPolicy.restoreMilliseconds
            )]
        )
    }

    func testLocalStopUnschedulesAndCannotRestartBeforeNextTurn() throws {
        var policy = try playingPolicy()

        XCTAssertEqual(policy.reduce(.localStop), [.stopAndUnschedule])
        XCTAssertTrue(policy.state.wasLocallyStopped)
        XCTAssertEqual(policy.state.playbackState, .stopped)
        XCTAssertEqual(policy.reduce(.speakingChanged(false)), [])
        XCTAssertEqual(policy.reduce(.voiceProcessingChanged(isReady: true)), [])

        let next = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-2")).scheduledStart
        )
        XCTAssertFalse(policy.state.wasLocallyStopped)
        XCTAssertEqual(next.turnID, "turn-2")
    }

    func testMatchingCompletionStopsButStaleCompletionCannotStopNewTurn() throws {
        var policy = try playingPolicy(turnID: "turn-1")
        let current = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-2")).scheduledStart
        )

        XCTAssertEqual(policy.reduce(.turnCompleted(id: "turn-1")), [])
        XCTAssertEqual(policy.state.activeTurnID, "turn-2")
        policy.reduce(.delayedStartElapsed(
            turnID: current.turnID,
            generation: current.generation
        ))

        XCTAssertEqual(policy.reduce(.turnCompleted(id: "turn-2")), [.stopAndUnschedule])
        XCTAssertNil(policy.state.activeTurnID)
        XCTAssertEqual(policy.state.playbackState, .stopped)
    }

    func testDisconnectStopsAndInvalidatesPendingDelay() throws {
        var policy = enabledPolicy()
        let token = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-1")).scheduledStart
        )

        XCTAssertEqual(policy.reduce(.disconnected), [])
        XCTAssertFalse(policy.state.isConnected)
        XCTAssertNil(policy.state.activeTurnID)
        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: token.turnID,
                generation: token.generation
            )),
            []
        )
    }

    func testDisconnectStopsAnAudibleLoop() throws {
        var policy = try playingPolicy()

        XCTAssertEqual(policy.reduce(.disconnected), [.stopAndUnschedule])
        XCTAssertEqual(policy.state.playbackState, .stopped)
        XCTAssertNil(policy.state.activeTurnID)
    }

    func testRouteInvalidationStopsAndRecoverySchedulesFreshGeneration() throws {
        var policy = try playingPolicy()
        let oldGeneration = policy.state.generation

        XCTAssertEqual(policy.reduce(.routeInvalidated), [.stopAndUnschedule])
        XCTAssertFalse(policy.state.isRouteAvailable)
        XCTAssertFalse(policy.state.isVoiceProcessingReady)
        XCTAssertEqual(policy.state.playbackState, .stopped)

        let recovered = try XCTUnwrap(policy.reduce(.routeRecovered).scheduledStart)
        XCTAssertTrue(policy.state.isRouteAvailable)
        XCTAssertEqual(recovered.turnID, "turn-1")
        XCTAssertGreaterThan(recovered.generation, oldGeneration)
        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: "turn-1",
                generation: oldGeneration
            )),
            []
        )
    }

    func testRouteRecoveryDoesNotRestartLocallyStoppedTurn() throws {
        var policy = try playingPolicy()
        policy.reduce(.localStop)
        policy.reduce(.routeInvalidated)

        XCTAssertEqual(policy.reduce(.routeRecovered), [])
        XCTAssertEqual(policy.state.playbackState, .stopped)
    }

    func testDisablingStopsAndStaleTimerCannotRestart() throws {
        var policy = enabledPolicy()
        let token = try XCTUnwrap(
            policy.reduce(.turnStarted(id: "turn-1")).scheduledStart
        )

        XCTAssertEqual(policy.reduce(.configure(enabled: false, requestedGain: 0.05)), [])
        XCTAssertEqual(
            policy.reduce(.delayedStartElapsed(
                turnID: token.turnID,
                generation: token.generation
            )),
            []
        )
        XCTAssertFalse(policy.state.isEnabled)
    }

    func testDisablingStopsAnAudibleLoop() throws {
        var policy = try playingPolicy()

        XCTAssertEqual(
            policy.reduce(.configure(enabled: false, requestedGain: 0.05)),
            [.stopAndUnschedule]
        )
        XCTAssertEqual(policy.state.playbackState, .stopped)
    }

    func testEnablingDuringActiveTurnSchedulesFreshDelay() throws {
        var policy = WorkingAudioPolicy()
        XCTAssertEqual(policy.reduce(.turnStarted(id: "turn-1")), [])

        let token = try XCTUnwrap(
            policy.reduce(.configure(enabled: true, requestedGain: 0.04)).scheduledStart
        )
        XCTAssertEqual(token.turnID, "turn-1")
        XCTAssertEqual(policy.state.configuredGain, 0.04)
    }

    func testVolumeIsClampedAndLiveChangeFadesOnlyAnAudibleLoop() throws {
        XCTAssertEqual(WorkingAudioPolicy.clampedGain(-1), 0)
        XCTAssertEqual(WorkingAudioPolicy.clampedGain(.nan), 0)
        XCTAssertEqual(WorkingAudioPolicy.clampedGain(-.infinity), 0)
        XCTAssertEqual(
            WorkingAudioPolicy.clampedGain(.infinity),
            WorkingAudioPolicy.maximumGain
        )
        XCTAssertEqual(
            WorkingAudioPolicy.clampedGain(1),
            WorkingAudioPolicy.maximumGain
        )

        var policy = try playingPolicy()
        XCTAssertEqual(
            policy.reduce(.configure(enabled: true, requestedGain: 1)),
            [.fadeTo(
                gain: WorkingAudioPolicy.maximumGain,
                durationMilliseconds: WorkingAudioPolicy.restoreMilliseconds
            )]
        )
        XCTAssertEqual(
            policy.state.playbackState,
            .playing(gain: WorkingAudioPolicy.maximumGain)
        )

        policy.reduce(.speakingChanged(true))
        XCTAssertEqual(
            policy.reduce(.configure(enabled: true, requestedGain: 0.02)),
            []
        )
        XCTAssertEqual(policy.state.playbackState, .ducked)
        XCTAssertEqual(
            policy.reduce(.speakingChanged(false)),
            [.fadeTo(
                gain: 0.02,
                durationMilliseconds: WorkingAudioPolicy.restoreMilliseconds
            )]
        )
    }

    func testOverlappingBlockersRestoreOnlyAfterLastOneClears() throws {
        var policy = try playingPolicy()
        policy.reduce(.speakingChanged(true))
        policy.reduce(.approvalChanged(true))
        policy.reduce(.humanSpeechChanged(true))

        XCTAssertEqual(policy.reduce(.speakingChanged(false)), [])
        XCTAssertEqual(policy.reduce(.approvalChanged(false)), [])
        XCTAssertEqual(
            policy.reduce(.humanSpeechChanged(false)),
            [.fadeTo(
                gain: WorkingAudioPolicy.defaultGain,
                durationMilliseconds: WorkingAudioPolicy.restoreMilliseconds
            )]
        )
    }

    private func enabledPolicy(
        gain: Double = WorkingAudioPolicy.defaultGain
    ) -> WorkingAudioPolicy {
        WorkingAudioPolicy(state: WorkingAudioPolicyState(
            isEnabled: true,
            configuredGain: gain
        ))
    }

    private func playingPolicy(
        turnID: String = "turn-1",
        gain: Double = WorkingAudioPolicy.defaultGain
    ) throws -> WorkingAudioPolicy {
        var policy = enabledPolicy(gain: gain)
        let token = try XCTUnwrap(
            policy.reduce(.turnStarted(id: turnID)).scheduledStart
        )
        policy.reduce(.delayedStartElapsed(
            turnID: token.turnID,
            generation: token.generation
        ))
        return policy
    }
}

private extension Array where Element == WorkingAudioPolicyEffect {
    var scheduledStart: (
        turnID: String,
        generation: UInt64,
        delayMilliseconds: UInt64
    )? {
        for effect in self {
            if case let .scheduleDelayedStart(turnID, generation, delayMilliseconds) = effect {
                return (turnID, generation, delayMilliseconds)
            }
        }
        return nil
    }
}
