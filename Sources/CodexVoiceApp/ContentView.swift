import Foundation
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.035, green: 0.045, blue: 0.075), .black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                Divider().overlay(Color.white.opacity(0.08))
                HStack(spacing: 0) {
                    conversation
                    Divider().overlay(Color.white.opacity(0.08))
                    voiceTrace
                }
            }

            if let approval = model.pendingApproval {
                approvalOverlay(approval)
            }
        }
        .preferredColorScheme(.dark)
        .task { model.prepare() }
        .sheet(isPresented: $model.isVoiceSettingsPresented) {
            VoiceSettingsView(model: model)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.cyan.opacity(0.14))
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.cyan)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 2) {
                Text("Codex Voice")
                    .font(.headline)
                Text(model.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            connectionBadge

            Button {
                model.showVoiceSettings()
            } label: {
                Image(systemName: "waveform.and.person.filled")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .help("Voice settings")

            Button {
                model.chooseWorkspace()
            } label: {
                Label(model.workspaceDisplayName, systemImage: "folder")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .disabled(model.isWorking || model.isConversationTransitioning)
            .help("Sandbox root: \(model.workspacePath)")

            Button(model.connectionPhase == .ready ? "Reconnect" : "Connect") {
                model.connect()
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .disabled(
                model.connectionPhase == .connecting
                    || model.isWorking
                    || model.isConversationTransitioning
            )
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private var connectionBadge: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(connectionColor)
                .frame(width: 8, height: 8)
            Text(model.connectionPhase.label)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(.white.opacity(0.06), in: Capsule())
    }

    private var connectionColor: Color {
        switch model.connectionPhase {
        case .ready: return .green
        case .connecting: return .yellow
        case .failed: return .red
        case .disconnected: return .secondary
        }
    }

    private var conversation: some View {
        VStack(spacing: 18) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    voiceStateCard
                    workspaceContextCard

                    ForEach(model.conversationMessages) { message in
                        messageCard(
                            title: message.role == .user ? "You" : "Codex",
                            text: message.text,
                            tint: message.role == .user ? .cyan : .purple,
                            icon: message.role == .user ? "person.wave.2" : "terminal"
                        )
                    }

                    if !model.liveTranscript.isEmpty,
                       model.conversationMessages.last?.text != model.liveTranscript {
                        messageCard(
                            title: "You · live transcript",
                            text: model.liveTranscript,
                            tint: .cyan,
                            icon: "waveform"
                        )
                    }

                    if let activity = model.workActivity {
                        activityCard(activity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }

            composer
        }
        .frame(maxWidth: .infinity)
    }

    private var workspaceContextCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.cyan)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Sandbox root · \(model.workspaceDisplayName)")
                        .font(.callout.weight(.semibold))
                    Text(model.workspacePath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("All coding turns start here; writes are confined to this folder.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reveal") { model.revealWorkspaceInFinder() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            if model.effectiveWorkingPath != model.workspacePath {
                Divider().overlay(Color.white.opacity(0.06))
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "folder.badge.gearshape")
                        .foregroundStyle(.indigo)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Working in · \(model.effectiveWorkingDisplayName)")
                            .font(.callout.weight(.semibold))
                        Text(model.effectiveWorkingPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("Detected from an App Server activity event; it is still inside the sandbox root.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reveal") { model.revealEffectiveWorkingDirectoryInFinder() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Work here") { model.adoptEffectiveWorkingDirectoryAsWorkspace() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!model.canAdoptEffectiveWorkingDirectory)
                        .help("Make this folder the selected sandbox root and use its own conversation")
                }
            }

            Divider().overlay(Color.white.opacity(0.06))
            HStack(spacing: 10) {
                Label(model.conversationContinuity.label, systemImage: "bubble.left.and.bubble.right.fill")
                    .font(.caption.weight(.medium))
                Text("…\(model.shortThreadID)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if model.turnsThisLaunch > 0 {
                    Text("· \(model.turnsThisLaunch) turn\(model.turnsThisLaunch == 1 ? "" : "s") this launch")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("Prompts share this context")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button("New conversation") { model.startNewConversation() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(
                        model.isWorking
                            || model.connectionPhase == .connecting
                            || model.isConversationTransitioning
                    )
            }
        }
        .padding(15)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15)
                .stroke(Color.white.opacity(0.07))
        }
    }

    private func activityCard(_ activity: AppModel.WorkActivity) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if model.isWorking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: activityIcon(activity.tone))
                        .foregroundStyle(activityColor(activity.tone))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(activity.title)
                        .font(.callout.weight(.semibold))
                    Text(activity.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.isWorking, let startedAt = model.turnStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(elapsedLabel(from: startedAt, to: context.date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 7) {
                Image(systemName: "folder")
                Text(activity.workingDirectory)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if model.activeTurnID != nil {
                    Spacer()
                    Text("turn …\(model.shortTurnID)")
                        .font(.caption2.monospaced())
                }
            }
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)

            if !model.workMilestones.isEmpty {
                Divider().overlay(Color.white.opacity(0.06))
                ForEach(model.workMilestones.prefix(3)) { milestone in
                    HStack(spacing: 7) {
                        Image(systemName: activityIcon(milestone.tone))
                            .foregroundStyle(activityColor(milestone.tone))
                        Text(milestone.title)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Text(milestone.occurredAt, style: .time)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(15)
        .background(activityColor(activity.tone).opacity(0.07), in: RoundedRectangle(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15)
                .stroke(activityColor(activity.tone).opacity(0.16))
        }
    }

    private func activityColor(_ tone: AppModel.ActivityTone) -> Color {
        switch tone {
        case .neutral: return .cyan
        case .success: return .green
        case .warning: return .yellow
        case .failure: return .red
        }
    }

    private func activityIcon(_ tone: AppModel.ActivityTone) -> String {
        switch tone {
        case .neutral: return "circle.dotted"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .failure: return "xmark.circle.fill"
        }
    }

    private func elapsedLabel(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var voiceStateCard: some View {
        HStack(spacing: 20) {
            ZStack {
                Circle()
                    .fill(voiceInputIsActive ? Color.cyan.opacity(0.25) : Color.white.opacity(0.06))
                    .frame(width: 76, height: 76)
                Circle()
                    .stroke(voiceInputIsActive ? Color.cyan : Color.white.opacity(0.12), lineWidth: 2)
                    .frame(width: voiceInputIsActive ? 70 : 62, height: voiceInputIsActive ? 70 : 62)
                    .animation(.easeInOut(duration: 0.22), value: voiceInputIsActive)
                Image(systemName: voiceInputIsActive ? "waveform" : "mic.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(voiceInputIsActive ? .cyan : .white)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(voiceActivityTitle)
                    .font(.title3.weight(.semibold))
                Text(model.hotKeyStatus)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(model.handsFreeEnabled
                     ? model.passiveBargeInEnabled
                        ? "Stays available during OpenAI speech; interrupt naturally or say “Stop.”"
                        : "Say “Hey Codex” once, then continue naturally until “Go to sleep.”"
                     : "Tap to listen; Codex sends after a short silence.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(model.handsFreeEnabled
                     ? "Wake detection and transcription stay on this Mac."
                     : "Audio stays local; Codex remains the only task authority.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(
                    "Hands-free",
                    isOn: Binding(
                        get: { model.handsFreeEnabled },
                        set: { model.setHandsFreeEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.top, 4)
            }

            Spacer()

            pttButton
        }
        .padding(18)
        .background(.ultraThinMaterial.opacity(0.55), in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white.opacity(0.08))
        }
    }

    private var voiceActivityTitle: String {
        if model.isListening && model.isSpeaking {
            return "Speaking · listening for interruption"
        }
        if model.isListening { return "Listening" }
        if model.isSpeaking { return "Speaking" }
        if model.isWakePhraseMonitoring { return "Waiting for “Hey Codex”" }
        return model.conversationStatusLabel
    }

    private var voiceInputIsActive: Bool {
        model.isListening || model.isWakePhraseMonitoring
    }

    private var pttButton: some View {
        Button {
            model.togglePushToTalk()
        } label: {
            ZStack {
                Circle()
                    .fill(voiceButtonColor)
                Image(systemName: voiceButtonIcon)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.black)
            }
            .frame(width: 58, height: 58)
            .shadow(color: voiceButtonColor.opacity(0.35), radius: 16)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(voiceButtonLabel)
        .help(voiceButtonLabel)
    }

    private var voiceButtonColor: Color {
        if model.handsFreeEnabled {
            if model.isSpeaking { return .red }
            return model.isHandsFreeAwake ? .indigo : .cyan
        }
        return model.isListening ? .red : .cyan
    }

    private var voiceButtonIcon: String {
        if model.handsFreeEnabled {
            if model.isSpeaking { return "stop.fill" }
            return model.isHandsFreeAwake ? "moon.zzz.fill" : "wave.3.right"
        }
        return model.isListening ? "stop.fill" : "mic.fill"
    }

    private var voiceButtonLabel: String {
        if model.handsFreeEnabled {
            if model.isSpeaking { return "Interrupt speech and listen" }
            return model.isHandsFreeAwake ? "Put Hands-free to sleep" : "Wake Hands-free"
        }
        return model.isListening ? "Stop listening" : "Start listening"
    }

    private var composer: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                TextField("Ask Codex to build, inspect, or change something…", text: $model.prompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .onSubmit { model.sendCurrentPrompt() }

                Button {
                    model.sendCurrentPrompt()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .disabled(
                    model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || model.isConversationTransitioning
                )
            }
            .padding(14)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))

            HStack(spacing: 10) {
                Button {
                    model.askCalendarToday()
                } label: {
                    Label("Today’s meetings", systemImage: "calendar")
                }
                .buttonStyle(.bordered)
                .disabled(model.isConversationTransitioning)

                if model.activeTurnID != nil {
                    TextField("Correct the active task…", text: $model.correction)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.steerActiveTurn() }

                    Button("Steer") { model.steerActiveTurn() }
                        .buttonStyle(.bordered)
                        .disabled(model.correction.isEmpty)

                    Button(role: .destructive) {
                        model.stopActiveTask()
                    } label: {
                        Label("Stop", systemImage: "stop.circle")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 22)
    }

    private var voiceTrace: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Voice Trace")
                        .font(.headline)
                    Text("Every spoken claim has a source event")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(model.traceRows.count)")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.07), in: Capsule())
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    if model.traceRows.isEmpty {
                        ContentUnavailableView(
                            "No spoken events yet",
                            systemImage: "waveform.badge.magnifyingglass",
                            description: Text("Progress and final speech will be linked to App Server events here.")
                        )
                        .frame(height: 360)
                    } else {
                        ForEach(model.traceRows) { row in
                            traceCard(row)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 390)
        .background(Color.black.opacity(0.18))
    }

    private func traceCard(_ row: AppModel.TraceRow) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundStyle(.cyan)
                Text(row.spokenText)
                    .font(.callout.weight(.medium))
                    .lineLimit(3)
            }
            Divider().overlay(Color.white.opacity(0.08))
            HStack {
                Text(row.sourceMethod)
                    .font(.caption.monospaced())
                    .foregroundStyle(.purple)
                Spacer()
                Text(row.timestamp, style: .time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(row.outcome)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(row.sourceID)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary.opacity(0.7))
                .lineLimit(1)
        }
        .padding(13)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13)
                .stroke(Color.white.opacity(0.06))
        }
    }

    private func messageCard(title: String, text: String, tint: Color, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.body)
                .textSelection(.enabled)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.075), in: RoundedRectangle(cornerRadius: 14))
    }

    private func approvalOverlay(_ approval: AppModel.ApprovalPrompt) -> some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                Label(approval.title, systemImage: "exclamationmark.shield.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.yellow)

                Text(approval.detail)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

                Text("This decision is bound to request ID \(approval.id.description).")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Button("Decline", role: .destructive) {
                        model.answerApproval(accept: false)
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("Approve once") {
                        model.answerApproval(accept: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!approval.supportsSimpleDecision)
                }
            }
            .padding(22)
            .frame(width: 560)
            .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(Color.white.opacity(0.12))
            }
            .shadow(radius: 40)
        }
    }
}
