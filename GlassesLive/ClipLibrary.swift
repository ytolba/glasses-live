import AVFoundation
import Photos
import SwiftUI
import UIKit

/// One line of the conversation inside a clip, timed from the clip's start.
struct ClipTurn: Codable, Hashable, Identifiable {
  var id: Double { start * 1000 + (speaker == .you ? 0 : 0.5) }
  var speaker: Caption.Speaker
  var text: String
  var start: Double
  var end: Double
}

/// A question and its answer: the natural unit to share on its own.
struct Moment: Hashable, Identifiable {
  var id: Double { start }
  var question: String?
  var answer: String?
  var start: Double
  var end: Double
}

struct Clip: Codable, Hashable, Identifiable {
  var id: String { fileName }
  var fileName: String
  var createdAt: Date
  var duration: Double
  var source: String
  var turns: [ClipTurn]

  var url: URL { ClipLibrary.clipsFolder.appendingPathComponent(fileName) }

  var title: String {
    if let first = turns.first(where: { $0.speaker == .you })?.text, !first.isEmpty {
      return first.prefix(1).uppercased() + first.dropFirst()
    }
    return "Session"
  }

  var durationText: String { Self.format(duration) }

  /// "Dec 19, 10:10 · 2 moments"
  var subtitle: String {
    let date = createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    let count = moments.count
    return count == 0 ? date : "\(date) · \(count) moment\(count == 1 ? "" : "s")"
  }

  /// A moment with no caption on screen, for a clean thumbnail.
  var thumbnailTime: Double {
    let busy = turns.map { ($0.start - 0.2, $0.end + 3.7) }.sorted { $0.0 < $1.0 }
    var t = min(0.8, duration / 2)
    for (from, to) in busy where t > from && t < to { t = to + 0.3 }
    return t < duration - 0.2 ? t : min(1.0, duration / 2)
  }

  static func format(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return String(format: "%d:%02d", s / 60, s % 60)
  }

  /// Each thing you said plus everything the AI said back, until you spoke again.
  var moments: [Moment] {
    var result: [Moment] = []
    var current: Moment?
    for turn in turns {
      switch turn.speaker {
      case .you:
        if var c = current {
          if c.answer != nil || c.question == nil {
            result.append(c)
            current = Moment(question: turn.text, answer: nil, start: turn.start, end: turn.end)
          } else {
            c.question = [c.question, turn.text].compactMap { $0 }.joined(separator: " ")
            c.end = turn.end
            current = c
          }
        } else {
          current = Moment(question: turn.text, answer: nil, start: turn.start, end: turn.end)
        }
      case .ai:
        var c = current ?? Moment(question: nil, answer: nil, start: turn.start, end: turn.end)
        c.answer = [c.answer, turn.text].compactMap { $0 }.joined(separator: " ")
        c.end = max(c.end, turn.end)
        current = c
      }
    }
    if let current { result.append(current) }
    return result.filter { ($0.answer ?? $0.question ?? "").count > 1 }
  }
}

/// Clips live in the app's Documents folder, so they also show up in the Files app under
/// "On My iPhone › Glasses Live". Details (transcript, timing) sit next to them in Application
/// Support; thumbnails are a cache.
@MainActor
final class ClipLibrary: ObservableObject {
  @Published private(set) var clips: [Clip] = []
  @Published private(set) var thumbnails: [String: UIImage] = [:]

  nonisolated static let clipsFolder: URL = {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    return docs
  }()
  nonisolated static let metaFolder: URL = {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let url = support.appendingPathComponent("ClipDetails", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }()
  nonisolated static let thumbFolder: URL = {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    let url = caches.appendingPathComponent("ClipThumbs", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }()

  init() { reload() }

  /// A fresh file name for a recording that is about to start.
  nonisolated static func newClipURL(at date: Date = Date()) -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
    return clipsFolder.appendingPathComponent("Glasses Live \(formatter.string(from: date)).mp4")
  }

  func reload() {
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(at: Self.clipsFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
    var loaded: [Clip] = []
    for file in files where file.pathExtension.lowercased() == "mp4" {
      let metaURL = Self.metaFolder.appendingPathComponent(file.lastPathComponent + ".json")
      if let data = try? Data(contentsOf: metaURL), let clip = try? JSONDecoder.clips.decode(Clip.self, from: data) {
        loaded.append(clip)
      } else {
        // A clip without details (e.g. dropped in through Files): still list it.
        let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let duration = CMTimeGetSeconds(AVURLAsset(url: file).duration)
        loaded.append(Clip(fileName: file.lastPathComponent, createdAt: created, duration: duration.isFinite ? duration : 0, source: "", turns: []))
      }
    }
    clips = loaded.sorted { $0.createdAt > $1.createdAt }
    for clip in clips where thumbnails[clip.id] == nil { loadThumbnail(clip) }
  }

  func add(_ clip: Clip) {
    let metaURL = Self.metaFolder.appendingPathComponent(clip.fileName + ".json")
    if let data = try? JSONEncoder.clips.encode(clip) { try? data.write(to: metaURL) }
    clips.insert(clip, at: 0)
    loadThumbnail(clip)
  }

  func delete(_ clip: Clip) {
    let fm = FileManager.default
    try? fm.removeItem(at: clip.url)
    try? fm.removeItem(at: Self.metaFolder.appendingPathComponent(clip.fileName + ".json"))
    try? fm.removeItem(at: Self.thumbFolder.appendingPathComponent(clip.fileName + ".jpg"))
    clips.removeAll { $0.id == clip.id }
    thumbnails[clip.id] = nil
  }

  private func loadThumbnail(_ clip: Clip) {
    let cacheURL = Self.thumbFolder.appendingPathComponent(clip.fileName + ".jpg")
    let url = clip.url
    let at = clip.thumbnailTime
    Task.detached(priority: .utility) {
      var image = UIImage(contentsOfFile: cacheURL.path)
      if image == nil {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 854)
        if let cg = try? await generator.image(at: CMTime(seconds: at, preferredTimescale: 600)).image {
          let made = UIImage(cgImage: cg)
          try? made.jpegData(compressionQuality: 0.8)?.write(to: cacheURL)
          image = made
        }
      }
      if let image {
        await MainActor.run { self.thumbnails[clip.id] = image }
      }
    }
  }

  // MARK: - Sharing

  /// Cuts one moment out of a clip into its own file (a little padding either side).
  func exportMoment(_ moment: Moment, of clip: Clip) async throws -> URL {
    let asset = AVURLAsset(url: clip.url)
    let start = max(0, moment.start - 0.6)
    let end = min(clip.duration, moment.end + 1.4)
    guard end > start + 0.5 else { throw LiveError("That moment is too short to cut") }
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
      throw LiveError("Couldn't prepare the export")
    }
    let words = (moment.question ?? moment.answer ?? "Moment")
      .split(separator: " ").prefix(6).joined(separator: " ")
      .replacingOccurrences(of: "/", with: "-")
      .trimmingCharacters(in: .punctuationCharacters)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Moments", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let out = folder.appendingPathComponent("\(words.isEmpty ? "Moment" : words).mp4")
    try? FileManager.default.removeItem(at: out)
    session.outputURL = out
    session.outputFileType = .mp4
    session.shouldOptimizeForNetworkUse = true
    session.timeRange = CMTimeRange(
      start: CMTime(seconds: start, preferredTimescale: 600),
      end: CMTime(seconds: end, preferredTimescale: 600))
    nonisolated(unsafe) let unsafeSession = session
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      unsafeSession.exportAsynchronously {
        if unsafeSession.status == .completed {
          cont.resume()
        } else {
          cont.resume(throwing: unsafeSession.error ?? LiveError("Export failed"))
        }
      }
    }
    return out
  }

  /// Saves a video file to the Photos library (asks for add-only access the first time).
  func saveToPhotos(_ url: URL) async throws {
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else {
      throw LiveError("Photos access is off. Turn it on in Settings › Glasses Live › Photos.")
    }
    try await PHPhotoLibrary.shared().performChanges {
      PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
    }
  }
}

extension JSONEncoder {
  static let clips: JSONEncoder = {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    return e
  }()
}

extension JSONDecoder {
  static let clips: JSONDecoder = {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
  }()
}
