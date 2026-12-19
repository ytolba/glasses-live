import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var settings: LiveSettings
  @EnvironmentObject private var glasses: GlassesCamera
  @Environment(\.dismiss) private var dismiss

  private let voices = ["marin", "nader", "yomna", "pearl", "halo", "vesper", "bossa", "tempo", "nuri"]

  var body: some View {
    NavigationStack {
      Form {
        Section {
          SecureField("sk-…", text: $settings.apiKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } header: {
          Text("OpenAI API key")
        } footer: {
          Text("Kept in this phone's Keychain. Used only when no server URL is set below. GPT-Live costs about $0.07 a minute with video.")
        }

        Section {
          TextField("https://your-worker.workers.dev/session", text: $settings.serverURL)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          SecureField("App token", text: $settings.serverToken)
            .textInputAutocapitalization(.never)
        } header: {
          Text("Your server (optional)")
        } footer: {
          Text("If set, the app asks this server to open the session, so the OpenAI key never sits on the phone. See server/ in the repo.")
        }

        Section {
          Toggle("Record every session", isOn: $settings.autoRecord)
          Toggle("Captions and label on clips", isOn: $settings.clipOverlay)
          Toggle("Use WebRTC's own audio", isOn: $settings.useBuiltInAudio)
        } header: {
          Text("Clips")
        } footer: {
          Text(
            "Clips hold the camera, your voice and the AI's voice. Find them under the clips button, or in the Files app (On My iPhone › Glasses Live)."
              + (settings.useBuiltInAudio != LiveClient.useBuiltInAudio
                ? " Restart the app for the audio change to apply." : "")
              + (settings.useBuiltInAudio ? " With WebRTC's own audio, clips can't be recorded." : ""))
        }

        Section("Voice and timing") {
          Picker("Voice", selection: $settings.voice) {
            ForEach(voices + (voices.contains(settings.voice) ? [] : [settings.voice]), id: \.self) {
              Text($0.capitalized).tag($0)
            }
          }
          Picker("Reply speed", selection: $settings.eagerness) {
            Text("Patient").tag("low")
            Text("Normal").tag("medium")
            Text("Quick").tag("high")
          }
          TextField("Model", text: $settings.model)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }

        Section {
          TextEditor(text: $settings.instructions)
            .frame(minHeight: 180)
          Button("Reset to default") { settings.instructions = LiveSettings.defaultInstructions }
        } header: {
          Text("Instructions")
        } footer: {
          Text("Voice, model and instructions apply the next time you go live.")
        }

        Section("Glasses") {
          if glasses.isRegistered {
            Button("Disconnect this app from Meta AI", role: .destructive) { glasses.unregister() }
          } else {
            Button("Set up with Meta AI") { glasses.register() }
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(Brand.ink.ignoresSafeArea())
      .tint(Brand.pink)
      .navigationTitle("Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
  }
}
