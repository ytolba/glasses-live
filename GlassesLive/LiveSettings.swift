import Foundation
import Security

/// What the app sends when it opens a GPT-Live session. The OpenAI key lives in the Keychain;
/// everything else in UserDefaults.
@MainActor
final class LiveSettings: ObservableObject {
  static let defaultInstructions = """
    You are a voice assistant the user wears. The video you receive comes from the camera in \
    their Meta Ray-Ban glasses, so it is their first-person view: "this", "that" and "here" mean \
    what is in front of them. Talk naturally and keep replies short, because they hear you \
    through the glasses' small speakers. Describe or read what you see only when it helps or \
    when asked. If the picture is too blurry or dark to be sure, say so and ask them to hold \
    still or move closer instead of guessing.
    """

  @Published var apiKey: String { didSet { Keychain.set(apiKey, for: "openai_api_key") } }
  @Published var serverURL: String { didSet { save(serverURL, "serverURL") } }
  @Published var serverToken: String { didSet { Keychain.set(serverToken, for: "server_token") } }
  @Published var model: String { didSet { save(model, "model") } }
  @Published var voice: String { didSet { save(voice, "voice") } }
  @Published var eagerness: String { didSet { save(eagerness, "eagerness") } }
  @Published var instructions: String { didSet { save(instructions, "instructions") } }
  /// Record every session as a clip, from the moment it goes live.
  @Published var autoRecord: Bool { didSet { UserDefaults.standard.set(autoRecord, forKey: "autoRecord") } }
  /// Burn captions and the "Glasses Live" label into clips.
  @Published var clipOverlay: Bool { didSet { UserDefaults.standard.set(clipOverlay, forKey: "clipOverlay") } }
  /// Use WebRTC's own audio instead (no sound in clips). Applies after a relaunch.
  @Published var useBuiltInAudio: Bool { didSet { UserDefaults.standard.set(useBuiltInAudio, forKey: "useBuiltInAudio") } }

  init() {
    let d = UserDefaults.standard
    apiKey = Keychain.get("openai_api_key") ?? ""
    serverToken = Keychain.get("server_token") ?? ""
    serverURL = d.string(forKey: "serverURL") ?? ""
    model = d.string(forKey: "model") ?? "gpt-live-1.2"
    voice = d.string(forKey: "voice") ?? "marin"
    eagerness = d.string(forKey: "eagerness") ?? "medium"
    instructions = d.string(forKey: "instructions") ?? Self.defaultInstructions
    autoRecord = d.object(forKey: "autoRecord") as? Bool ?? true
    clipOverlay = d.object(forKey: "clipOverlay") as? Bool ?? true
    useBuiltInAudio = d.bool(forKey: "useBuiltInAudio")
  }

  var usesServer: Bool { !serverURL.trimmingCharacters(in: .whitespaces).isEmpty }
  var isReady: Bool { usesServer || !apiKey.trimmingCharacters(in: .whitespaces).isEmpty }

  /// The `session` object for POST /v1/live/sessions.
  var sessionJSON: [String: Any] {
    [
      "model": model,
      "instructions": instructions,
      "speech_eagerness": eagerness,
      "audio": ["output": ["voice": voice]],
    ]
  }

  private func save(_ value: String, _ key: String) {
    UserDefaults.standard.set(value, forKey: key)
  }
}

enum Keychain {
  private static let service = Bundle.main.bundleIdentifier ?? "glasseslive"

  static func get(_ account: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
    ]
    var out: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
      let data = out as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func set(_ value: String, for account: String) {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(base as CFDictionary)
    guard !value.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(value.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
}
