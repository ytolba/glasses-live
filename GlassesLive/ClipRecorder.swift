import AVFoundation
import CoreImage
import UIKit
import WebRTC
import os

/// What the clip shows at the bottom of the frame: who is talking and the words so far.
struct Caption: Equatable, Sendable {
  enum Speaker: String, Codable, Sendable { case you, ai }
  var speaker: Speaker
  var text: String
}

/// Records a session to a 720×1280 H.264 MP4 as it happens. Frames come from the live video
/// track (glasses or iPhone camera, already the picture the AI sees), are filled to 9:16 and get
/// the caption and a small label burned in. Sound is your mic and the AI's voice, mixed by
/// `AudioTap`. If the picture stops (camera off, video paused), it keeps writing a dark frame so
/// the clip never freezes and the captions keep moving.
final class ClipRecorder: NSObject, RTCVideoRenderer, @unchecked Sendable {
  static let size = CGSize(width: 720, height: 1280)
  private static let audioRate: Double = 48_000
  private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "glasseslive", category: "clips")

  private let queue = DispatchQueue(label: "glasseslive.recorder", qos: .userInitiated)
  private let ci = CIContext(options: [.cacheIntermediates: false])
  private let state = OSAllocatedUnfairLock(initialState: Shared())
  private struct Shared {
    var recording = false
    var framesInFlight = 0
    var caption: Caption?
    var showOverlay = true
  }

  // Touched only on `queue`.
  private var writer: AVAssetWriter?
  private var videoInput: AVAssetWriterInput?
  private var audioInput: AVAssetWriterInput?
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var tap: AudioTap?
  private var timer: DispatchSourceTimer?
  private var start = CMTime.invalid
  private var lastVideoPTS = CMTime.invalid
  private var lastRealFrameHost = CMTime.invalid
  private var audioOrigin = CMTime.invalid
  private var audioWritten: Int64 = 0
  private var converterRate: Double = 0
  private var resamplePos: Double = 0
  private var lastSample: Int16 = 0
  private var drawnCaption: Caption?
  private var captionImage: CIImage?
  private var badgeImage: CIImage?
  private var placeholder: CIImage?

  var isRecording: Bool { state.withLock { $0.recording } }

  func setCaption(_ caption: Caption?) { state.withLock { $0.caption = caption } }

  // MARK: - Start / stop

  func start(to url: URL, tap: AudioTap, overlay: Bool, badge: String) throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    writer.shouldOptimizeForNetworkUse = true

    let video = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: Int(Self.size.width),
        AVVideoHeightKey: Int(Self.size.height),
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: 10_000_000,
          AVVideoExpectedSourceFrameRateKey: 30,
          AVVideoMaxKeyFrameIntervalKey: 60,
          AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ],
      ])
    video.expectsMediaDataInRealTime = true
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: video,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: Int(Self.size.width),
        kCVPixelBufferHeightKey as String: Int(Self.size.height),
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        kCVPixelBufferMetalCompatibilityKey as String: true,
      ])

    let audio = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVNumberOfChannelsKey: 1,
        AVSampleRateKey: Self.audioRate,
        AVEncoderBitRateKey: 128_000,
      ])
    audio.expectsMediaDataInRealTime = true

    guard writer.canAdd(video), writer.canAdd(audio) else { throw LiveError("Couldn't set up the clip file") }
    writer.add(video)
    writer.add(audio)
    guard writer.startWriting() else { throw writer.error ?? LiveError("Couldn't start the clip file") }

    let now = Self.hostNow()
    writer.startSession(atSourceTime: now)

    queue.sync {
      self.writer = writer
      self.videoInput = video
      self.audioInput = audio
      self.adaptor = adaptor
      self.tap = tap
      self.start = now
      self.lastVideoPTS = .invalid
      self.lastRealFrameHost = .invalid
      self.audioOrigin = .invalid
      self.audioWritten = 0
      self.converterRate = 0
      self.drawnCaption = nil
      self.captionImage = nil
      self.badgeImage = overlay ? Self.renderBadge(badge) : nil
      self.placeholder = Self.renderPlaceholder()
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(66))
      timer.setEventHandler { [weak self] in self?.tick() }
      timer.resume()
      self.timer = timer
    }
    tap.setBuffering(true)
    state.withLock {
      $0.recording = true
      $0.showOverlay = overlay
      $0.framesInFlight = 0
    }
    Self.log.info("Recording to \(url.lastPathComponent)")
  }

  /// Finishes the file. Returns its duration in seconds, or nil if nothing usable was written.
  func stop() async -> Double? {
    guard state.withLock({ s -> Bool in
      let was = s.recording
      s.recording = false
      return was
    }) else { return nil }

    return await withCheckedContinuation { cont in
      queue.async {
        self.timer?.cancel()
        self.timer = nil
        self.drainAudio()
        self.tap?.setBuffering(false)
        guard let writer = self.writer, writer.status == .writing else {
          Self.log.error("Clip writer failed: \(String(describing: self.writer?.error))")
          self.reset()
          cont.resume(returning: nil)
          return
        }
        let end = self.lastVideoPTS.isValid ? self.lastVideoPTS : Self.hostNow()
        let duration = CMTimeSubtract(end, self.start).seconds
        writer.endSession(atSourceTime: end)
        self.videoInput?.markAsFinished()
        self.audioInput?.markAsFinished()
        writer.finishWriting {
          let ok = writer.status == .completed
          if !ok { Self.log.error("Clip finish failed: \(String(describing: writer.error))") }
          self.queue.async { self.reset() }
          cont.resume(returning: ok && duration > 0.5 ? duration : nil)
        }
      }
    }
  }

  private func reset() {
    writer = nil
    videoInput = nil
    audioInput = nil
    adaptor = nil
    tap = nil
  }

  // MARK: - Video (RTCVideoRenderer, called on WebRTC's thread)

  func setSize(_ size: CGSize) {}

  func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame, let buffer = frame.buffer as? RTCCVPixelBuffer else { return }
    let accept = state.withLock { s -> Bool in
      guard s.recording, s.framesInFlight < 3 else { return false }
      s.framesInFlight += 1
      return true
    }
    guard accept else { return }
    let host = Self.hostNow()
    queue.async {
      defer { self.state.withLock { $0.framesInFlight -= 1 } }
      guard let image = Self.image(from: buffer, rotation: frame.rotation) else { return }
      self.lastRealFrameHost = host
      self.appendFrame(Self.fill(image), at: host)
    }
  }

  /// Runs ~15 times a second while recording: writes mixed audio, and a dark frame when no
  /// picture has arrived for a moment.
  private func tick() {
    drainAudio()
    let now = Self.hostNow()
    let stale = !lastRealFrameHost.isValid || CMTimeSubtract(now, lastRealFrameHost).seconds > 0.4
    if stale, let placeholder { appendFrame(placeholder, at: now) }
  }

  private func appendFrame(_ picture: CIImage, at pts: CMTime) {
    guard let writer, writer.status == .writing, let videoInput, let adaptor,
      videoInput.isReadyForMoreMediaData
    else { return }
    if lastVideoPTS.isValid, CMTimeCompare(pts, lastVideoPTS) <= 0 { return }
    guard let pool = adaptor.pixelBufferPool else { return }
    var out: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
    guard let out else { return }

    var composed = picture
    let (caption, overlay) = state.withLock { ($0.caption, $0.showOverlay) }
    if overlay {
      if caption != drawnCaption {
        drawnCaption = caption
        captionImage = caption.map(Self.renderCaption)
      }
      if let captionImage { composed = captionImage.composited(over: composed) }
      if let badgeImage { composed = badgeImage.composited(over: composed) }
    }
    ci.render(
      composed, to: out, bounds: CGRect(origin: .zero, size: Self.size),
      colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    if adaptor.append(out, withPresentationTime: pts) { lastVideoPTS = pts }
  }

  // MARK: - Audio

  private func drainAudio() {
    guard let tap, let writer, writer.status == .writing, let audioInput else { return }
    let (samples, firstHost) = tap.drainMixed()
    guard !samples.isEmpty, firstHost != 0 else { return }
    if !audioOrigin.isValid {
      let first = CMClockMakeHostTimeFromSystemUnits(firstHost)
      audioOrigin = CMTimeCompare(first, start) < 0 ? start : first
    }
    guard let pcm = resample(samples, from: tap.sampleRate) else {
      Self.log.error("Audio: resample gave nothing for \(samples.count) samples")
      return
    }
    let pts = CMTimeAdd(audioOrigin, CMTime(value: audioWritten, timescale: CMTimeScale(Self.audioRate)))
    guard let sample = Self.sampleBuffer(pcm, rate: Self.audioRate, pts: pts) else {
      Self.log.error("Audio: couldn't wrap \(pcm.count) samples")
      return
    }
    if !audioInput.isReadyForMoreMediaData {
      Self.log.error("Audio: input not ready, dropped \(pcm.count) at \(pts.seconds - self.start.seconds)")
    } else if audioInput.append(sample) {
      audioWritten += Int64(pcm.count)
    } else {
      Self.log.error("Audio: append failed \(String(describing: writer.error))")
    }
  }

  /// The call runs at 16, 24 or 48 kHz depending on the route; the clip is always 48 kHz.
  /// Linear interpolation, carried across chunks so there are no seams (plenty for speech).
  private func resample(_ x: [Int16], from rate: Double) -> [Int16]? {
    if rate == Self.audioRate { return x }
    guard rate > 0, !x.isEmpty else { return nil }
    if converterRate != rate {
      converterRate = rate
      resamplePos = 0
      lastSample = 0
    }
    let step = rate / Self.audioRate
    var out = [Int16]()
    out.reserveCapacity(Int(Double(x.count) / step) + 2)
    var pos = resamplePos
    let last = Double(x.count - 1)
    while pos < last {
      let i = Int(pos.rounded(.down))
      let frac = pos - Double(i)
      let a = i < 0 ? Double(lastSample) : Double(x[i])
      let b = Double(x[i + 1])
      out.append(Int16(clamping: Int((a + (b - a) * frac).rounded())))
      pos += step
    }
    resamplePos = pos - Double(x.count)
    lastSample = x[x.count - 1]
    return out
  }

  private static func sampleBuffer(_ samples: [Int16], rate: Double, pts: CMTime) -> CMSampleBuffer? {
    var asbd = AudioStreamBasicDescription(
      mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
      mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
      mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    var format: CMAudioFormatDescription?
    guard
      CMAudioFormatDescriptionCreate(
        allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
        magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr, let format
    else { return nil }

    let bytes = samples.count * 2
    var block: CMBlockBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
        customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0,
        blockBufferOut: &block) == noErr, let block
    else { return nil }
    let copied = samples.withUnsafeBytes { raw in
      CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
    }
    guard copied == noErr else { return nil }

    var sample: CMSampleBuffer?
    guard
      CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count,
        presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sample) == noErr
    else { return nil }
    return sample
  }

  // MARK: - Pictures

  private static func hostNow() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

  /// The frame as WebRTC has it: maybe cropped (when the source adapts it) and maybe rotated
  /// (the iPhone camera delivers landscape buffers marked for rotation).
  private static func image(from buffer: RTCCVPixelBuffer, rotation: RTCVideoRotation) -> CIImage? {
    let pixels = buffer.pixelBuffer
    var image = CIImage(cvPixelBuffer: pixels)
    let height = CGFloat(CVPixelBufferGetHeight(pixels))
    if buffer.cropWidth > 0, buffer.cropHeight > 0 {
      let crop = CGRect(
        x: CGFloat(buffer.cropX), y: height - CGFloat(buffer.cropY) - CGFloat(buffer.cropHeight),
        width: CGFloat(buffer.cropWidth), height: CGFloat(buffer.cropHeight))
      image = image.cropped(to: crop)
    }
    switch rotation {
    case ._90: image = image.oriented(.right)
    case ._180: image = image.oriented(.down)
    case ._270: image = image.oriented(.left)
    default: break
    }
    return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
  }

  /// Scale to fill 720×1280, centred, cropped.
  private static func fill(_ image: CIImage) -> CIImage {
    let extent = image.extent
    guard extent.width > 0, extent.height > 0 else { return image }
    let scale = max(size.width / extent.width, size.height / extent.height)
    let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let dx = (size.width - scaled.extent.width) / 2 - scaled.extent.minX
    let dy = (size.height - scaled.extent.height) / 2 - scaled.extent.minY
    return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
      .cropped(to: CGRect(origin: .zero, size: size))
  }

  private static func renderPlaceholder() -> CIImage {
    let renderer = UIGraphicsImageRenderer(size: size, format: format())
    let image = renderer.image { ctx in
      let cg = ctx.cgContext
      let colors = [UIColor(red: 0.05, green: 0.05, blue: 0.09, alpha: 1).cgColor,
                    UIColor(red: 0.10, green: 0.07, blue: 0.18, alpha: 1).cgColor] as CFArray
      let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1])!
      cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
      let text = NSAttributedString(
        string: "Camera off",
        attributes: [
          .font: UIFont.systemFont(ofSize: 34, weight: .semibold),
          .foregroundColor: UIColor.white.withAlphaComponent(0.35),
        ])
      let bounds = text.boundingRect(with: size, options: [], context: nil)
      text.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: size.height * 0.42))
    }
    return CIImage(image: image) ?? CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
  }

  /// "● GLASSES LIVE · gpt-live-1.2" pill, top left.
  private static func renderBadge(_ label: String) -> CIImage? {
    let title = NSMutableAttributedString(
      string: "GLASSES LIVE",
      attributes: [
        .font: UIFont.systemFont(ofSize: 22, weight: .heavy),
        .foregroundColor: UIColor.white,
        .kern: 1.6,
      ])
    title.append(
      NSAttributedString(
        string: "  ·  \(label)",
        attributes: [
          .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
          .foregroundColor: UIColor.white.withAlphaComponent(0.7),
        ]))
    let textSize = title.boundingRect(with: CGSize(width: 600, height: 60), options: [], context: nil).size
    let pill = CGSize(width: ceil(textSize.width) + 84, height: 52)
    let renderer = UIGraphicsImageRenderer(size: pill, format: format())
    let image = renderer.image { _ in
      UIColor.black.withAlphaComponent(0.45).setFill()
      UIBezierPath(roundedRect: CGRect(origin: .zero, size: pill), cornerRadius: 26).fill()
      let dot = CGRect(x: 22, y: pill.height / 2 - 8, width: 16, height: 16)
      Brand.uiGradientColors.first!.setFill()
      UIBezierPath(ovalIn: dot).fill()
      title.draw(at: CGPoint(x: 50, y: (pill.height - textSize.height) / 2))
    }
    guard let ci = CIImage(image: image) else { return nil }
    return ci.transformed(by: CGAffineTransform(translationX: 40, y: size.height - 64 - pill.height))
  }

  /// The caption block: a speaker chip, then the words, on a dark rounded card in the lower third.
  private static func renderCaption(_ caption: Caption) -> CIImage {
    let maxWidth: CGFloat = size.width - 80 - 56
    let body = NSAttributedString(
      string: fitText(caption.text, width: maxWidth, lines: 3),
      attributes: [
        .font: UIFont.systemFont(ofSize: 40, weight: .bold).rounded,
        .foregroundColor: UIColor.white,
        .paragraphStyle: {
          let p = NSMutableParagraphStyle()
          p.lineSpacing = 2
          return p
        }(),
      ])
    let bodySize = body.boundingRect(
      with: CGSize(width: maxWidth, height: 400), options: [.usesLineFragmentOrigin], context: nil
    ).integral.size
    let chipText = NSAttributedString(
      string: caption.speaker == .you ? "YOU" : "GPT-LIVE",
      attributes: [
        .font: UIFont.systemFont(ofSize: 20, weight: .heavy),
        .foregroundColor: caption.speaker == .you ? UIColor.black : UIColor.white,
        .kern: 1.4,
      ])
    let chipTextSize = chipText.size()
    let chip = CGSize(width: ceil(chipTextSize.width) + 28, height: 34)
    let card = CGSize(width: max(bodySize.width, chip.width) + 56, height: bodySize.height + chip.height + 64)

    let renderer = UIGraphicsImageRenderer(size: card, format: format())
    let image = renderer.image { ctx in
      UIColor.black.withAlphaComponent(0.55).setFill()
      UIBezierPath(roundedRect: CGRect(origin: .zero, size: card), cornerRadius: 34).fill()
      let chipRect = CGRect(x: 28, y: 24, width: chip.width, height: chip.height)
      let chipPath = UIBezierPath(roundedRect: chipRect, cornerRadius: chip.height / 2)
      if caption.speaker == .you {
        UIColor.white.setFill()
        chipPath.fill()
      } else {
        ctx.cgContext.saveGState()
        chipPath.addClip()
        let gradient = CGGradient(
          colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
          colors: Brand.uiGradientColors.map(\.cgColor) as CFArray, locations: nil)!
        ctx.cgContext.drawLinearGradient(
          gradient, start: CGPoint(x: chipRect.minX, y: 0), end: CGPoint(x: chipRect.maxX, y: 0), options: [])
        ctx.cgContext.restoreGState()
      }
      chipText.draw(at: CGPoint(x: chipRect.minX + 14, y: chipRect.midY - chipTextSize.height / 2))
      body.draw(
        with: CGRect(x: 28, y: chipRect.maxY + 14, width: maxWidth, height: bodySize.height),
        options: [.usesLineFragmentOrigin], context: nil)
    }
    let ci = CIImage(image: image) ?? CIImage.empty()
    return ci.transformed(by: CGAffineTransform(translationX: (size.width - card.width) / 2, y: 150))
  }

  /// Keeps the tail of the text that fits in `lines` lines, cut at a word.
  private static func fitText(_ text: String, width: CGFloat, lines: Int) -> String {
    let font = UIFont.systemFont(ofSize: 40, weight: .bold).rounded
    let limit = font.lineHeight * CGFloat(lines) + 6
    var words = text.split(separator: " ", omittingEmptySubsequences: true)
    var candidate = words.joined(separator: " ")
    while words.count > 1 {
      let height = (candidate as NSString).boundingRect(
        with: CGSize(width: width, height: 1000), options: [.usesLineFragmentOrigin],
        attributes: [.font: font], context: nil
      ).height
      if height <= limit { break }
      words.removeFirst()
      candidate = "…" + words.joined(separator: " ")
    }
    return candidate
  }

  private static func format() -> UIGraphicsImageRendererFormat {
    let f = UIGraphicsImageRendererFormat()
    f.scale = 1
    f.opaque = false
    return f
  }
}

extension UIFont {
  var rounded: UIFont {
    guard let descriptor = fontDescriptor.withDesign(.rounded) else { return self }
    return UIFont(descriptor: descriptor, size: pointSize)
  }
}
