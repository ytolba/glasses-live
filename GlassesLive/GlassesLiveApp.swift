import MWDATCore
import SwiftUI

@main
struct GlassesLiveApp: App {
  @StateObject private var settings = LiveSettings()
  @StateObject private var glasses: GlassesCamera
  @StateObject private var live: LiveClient
  @StateObject private var library: ClipLibrary

  init() {
    do {
      try Wearables.configure()
      GlassesCamera.sdkReady = true
    } catch {
      NSLog("[GlassesLive] Wearables.configure failed: \(error)")
    }
    let library = ClipLibrary()
    _library = StateObject(wrappedValue: library)
    let live = LiveClient(library: library)
    _live = StateObject(wrappedValue: live)
    // Every decoded glasses frame goes straight into the WebRTC video track.
    _glasses = StateObject(wrappedValue: GlassesCamera(onFrame: { live.push(pixelBuffer: $0) }))
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(settings)
        .environmentObject(glasses)
        .environmentObject(live)
        .environmentObject(library)
        .preferredColorScheme(.dark)
        .tint(.white)
        .onOpenURL { url in
          // Meta AI calls back here after registration / permission prompts.
          guard
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
          else { return }
          Task {
            do {
              guard GlassesCamera.sdkReady else { return }
              _ = try await Wearables.shared.handleUrl(url)
            } catch {
              await MainActor.run { glasses.errorMessage = "\(error)" }
            }
          }
        }
        .task { await glasses.observeWiFiAwarePairing() }
        #if DEBUG
          .task {
            if ProcessInfo.processInfo.arguments.contains("-clipSelfTest") { live.runClipSelfTest() }
          }
        #endif
    }
  }
}
