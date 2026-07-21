import CodexVoiceCore
import SwiftUI

struct VoiceSettingsView: View {
    @ObservedObject var model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var apiKeyDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Voice Settings")
                        .font(.title2.weight(.semibold))
                    Text("Choose how Codex speaks. Agent decisions still come only from Codex App Server.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Speech output")
                    .font(.headline)

                Picker(
                    "Speech output",
                    selection: Binding(
                        get: { model.speechOutputProvider },
                        set: { model.setSpeechOutputProvider($0) }
                    )
                ) {
                    ForEach(SpeechOutputProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(model.isVoiceConfigurationLocked)

                if model.speechOutputProvider == .openAI {
                    Picker(
                        "Voice",
                        selection: Binding(
                            get: { model.openAIVoice },
                            set: { model.setOpenAIVoice($0) }
                        )
                    ) {
                        ForEach(OpenAIVoice.allCases) { voice in
                            Text(voice.displayName).tag(voice)
                        }
                    }
                    .disabled(model.isVoiceConfigurationLocked)
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                Toggle(
                    "Natural interruption (experimental)",
                    isOn: Binding(
                        get: { model.passiveBargeInEnabled },
                        set: { model.setPassiveBargeInEnabled($0) }
                    )
                )
                .disabled(
                    model.speechOutputProvider != .openAI
                        || !model.hasOpenAIAPIKey
                        || model.isVoiceConfigurationLocked
                )

                Text(model.passiveBargeInStatusText)
                    .font(.caption)
                    .foregroundStyle(
                        model.voiceProcessingState.isUnavailable ? .yellow : .secondary
                    )
                    .textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 9) {
                Toggle(
                    "Focus ambience while Codex works",
                    isOn: Binding(
                        get: { model.workingAmbienceEnabled },
                        set: { model.setWorkingAmbienceEnabled($0) }
                    )
                )

                HStack(spacing: 10) {
                    Image(systemName: "speaker.wave.1.fill")
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { model.workingAmbienceGain },
                            set: { model.setWorkingAmbienceGain($0) }
                        ),
                        in: 0.01...WorkingAudioPolicy.maximumGain,
                        step: 0.01
                    )
                    .disabled(!model.workingAmbienceEnabled)
                    Text("\(Int(model.workingAmbienceGain * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }

                Text("A quiet, locally generated focus bed begins only after App Server confirms an active turn. It ducks for speech, listening, and approvals, and stops at the terminal event.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("OpenAI API key")
                        .font(.headline)
                    Spacer()
                    Label(
                        model.hasOpenAIAPIKey ? "Stored in Keychain" : "Not configured",
                        systemImage: model.hasOpenAIAPIKey ? "checkmark.shield.fill" : "key"
                    )
                    .font(.caption)
                    .foregroundStyle(model.hasOpenAIAPIKey ? .green : .secondary)
                }

                SecureField(
                    model.hasOpenAIAPIKey
                        ? "Enter a new key to replace the stored key"
                        : "Paste your OpenAI project API key",
                    text: $apiKeyDraft
                )
                .textFieldStyle(.roundedBorder)
                .privacySensitive()
                .disabled(model.isVoiceConfigurationLocked)

                HStack {
                    Button(model.hasOpenAIAPIKey ? "Replace and use" : "Save and use") {
                        if model.saveOpenAIAPIKey(apiKeyDraft) {
                            apiKeyDraft = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || model.isVoiceConfigurationLocked
                    )

                    Button("Forget key", role: .destructive) {
                        apiKeyDraft = ""
                        model.forgetOpenAIAPIKey()
                    }
                    .disabled(!model.hasOpenAIAPIKey || model.isVoiceConfigurationLocked)

                    Spacer()

                    Button {
                        model.testNaturalVoice()
                    } label: {
                        if model.isTestingVoice {
                            Label("Testing…", systemImage: "waveform")
                        } else {
                            Label("Test voice", systemImage: "speaker.wave.2.fill")
                        }
                    }
                    .disabled(!model.canTestNaturalVoice)
                }
            }

            statusCard

            VStack(alignment: .leading, spacing: 6) {
                Label("Your key is saved in the encrypted macOS login Keychain, never UserDefaults or logs.", systemImage: "lock.fill")
                Label("For speech output, only the response text is sent to OpenAI; microphone transcription stays on-device.", systemImage: "mic.badge.plus")
                Label("When natural interruption is enabled, the on-device microphone remains active during OpenAI playback so Apple voice processing can remove speaker echo.", systemImage: "waveform.and.mic")
                Label("Focus ambience is generated on-device; no song, stream, or additional service is used.", systemImage: "music.note")
                Label("The natural voice is AI-generated.", systemImage: "sparkles")
                Label("If cloud speech fails before playback begins, Codex Voice automatically uses Apple speech.", systemImage: "arrow.triangle.branch")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if model.isVoiceConfigurationLocked {
                Label(
                    "Put Hands-free to sleep and finish the current task before changing or testing voice settings.",
                    systemImage: "exclamationmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.yellow)
            }
        }
        .padding(26)
        .frame(width: 620)
        .onDisappear { apiKeyDraft = "" }
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            Image(systemName: statusIcon)
                .font(.title3)
                .foregroundStyle(statusColor)
                .frame(width: 26)
            Text(model.naturalVoicePhase.label)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(13)
        .background(statusColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(statusColor.opacity(0.22))
        }
    }

    private var statusIcon: String {
        switch model.naturalVoicePhase {
        case .apple: return "desktopcomputer"
        case .needsCredential: return "key.fill"
        case .ready: return "checkmark.circle.fill"
        case .streaming: return "waveform"
        case .fallback: return "arrow.triangle.branch"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch model.naturalVoicePhase {
        case .apple: return .secondary
        case .needsCredential: return .orange
        case .ready: return .green
        case .streaming: return .cyan
        case .fallback: return .yellow
        case .failed: return .red
        }
    }
}

private extension VoiceProcessingState {
    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}
