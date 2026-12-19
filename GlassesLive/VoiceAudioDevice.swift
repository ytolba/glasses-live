import AVFoundation
import AudioToolbox
import WebRTC
import os

/// Plays and records the call audio for WebRTC with Apple's voice-processing I/O unit (the same
/// echo-cancelling unit WebRTC's own audio uses). Owning the unit means the app also hears both
/// sides of the conversation: what the mic picks up (you) and what WebRTC plays (the AI). Both go
/// to `tap`, for clips and the voice visuals.
///
/// WebRTC calls every method here from one thread of its own; the two render callbacks run on
/// the real-time audio thread.
final class VoiceAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
  let tap = AudioTap()

  private var delegate: RTCAudioDeviceDelegate?
  private var deliver: RTCAudioDeviceDeliverRecordedDataBlock?
  private var playout: RTCAudioDeviceGetPlayoutDataBlock?
  private var unit: AudioUnit?
  private var unitRunning = false
  private var rate: Double = 48_000
  private var ioDuration: TimeInterval = 0.01
  private let inputCapacity = 8192
  private let inputBuffer: UnsafeMutablePointer<Int16>
  private var observers: [NSObjectProtocol] = []
  private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "glasseslive", category: "audio")

  private(set) var isInitialized = false
  private(set) var isPlayoutInitialized = false
  private(set) var isRecordingInitialized = false
  private(set) var isPlaying = false
  private(set) var isRecording = false

  override init() {
    inputBuffer = .allocate(capacity: inputCapacity)
    inputBuffer.initialize(repeating: 0, count: inputCapacity)
    super.init()
  }

  deinit { inputBuffer.deallocate() }

  // MARK: - Parameters WebRTC reads

  var deviceInputSampleRate: Double { rate }
  var deviceOutputSampleRate: Double { rate }
  var inputIOBufferDuration: TimeInterval { ioDuration }
  var outputIOBufferDuration: TimeInterval { ioDuration }
  var inputNumberOfChannels: Int { 1 }
  var outputNumberOfChannels: Int { 1 }
  var inputLatency: TimeInterval { AVAudioSession.sharedInstance().inputLatency }
  var outputLatency: TimeInterval { AVAudioSession.sharedInstance().outputLatency }

  // MARK: - Lifecycle

  func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
    self.delegate = delegate
    deliver = delegate.deliverRecordedData
    playout = delegate.getPlayoutData
    readSessionParameters()
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) {
        [weak self] _ in
        self?.delegate?.dispatchAsync { self?.handleRouteChange() }
      },
      center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) {
        [weak self] note in
        let began =
          (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
          == AVAudioSession.InterruptionType.began.rawValue
        self?.delegate?.dispatchAsync { self?.handleInterruption(began: began) }
      },
    ]
    isInitialized = true
    return true
  }

  func terminateDevice() -> Bool {
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    disposeUnit()
    isPlaying = false
    isRecording = false
    isPlayoutInitialized = false
    isRecordingInitialized = false
    delegate = nil
    deliver = nil
    playout = nil
    isInitialized = false
    return true
  }

  func initializePlayout() -> Bool {
    isPlayoutInitialized = prepareUnit()
    return isPlayoutInitialized
  }

  func initializeRecording() -> Bool {
    isRecordingInitialized = prepareUnit()
    return isRecordingInitialized
  }

  func startPlayout() -> Bool {
    isPlaying = true
    return startUnitIfNeeded()
  }

  func stopPlayout() -> Bool {
    isPlaying = false
    stopUnitIfIdle()
    return true
  }

  func startRecording() -> Bool {
    isRecording = true
    return startUnitIfNeeded()
  }

  func stopRecording() -> Bool {
    isRecording = false
    stopUnitIfIdle()
    return true
  }

  // MARK: - The voice-processing unit

  private func readSessionParameters() {
    let session = AVAudioSession.sharedInstance()
    rate = session.sampleRate > 0 ? session.sampleRate : 48_000
    ioDuration = session.ioBufferDuration > 0 ? session.ioBufferDuration : 0.01
    tap.sampleRate = rate
  }

  private func ensureSessionCategory() {
    let session = AVAudioSession.sharedInstance()
    guard session.category != .playAndRecord else { return }
    try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker])
    try? session.setActive(true)
  }

  /// Creates (or re-creates for a new sample rate) the unit, set to 16-bit mono at the
  /// session's rate on both sides, so the mic and the playout stay in step.
  private func prepareUnit() -> Bool {
    ensureSessionCategory()
    let oldRate = rate
    readSessionParameters()
    if unit != nil, oldRate == rate { return true }
    disposeUnit()

    var description = AudioComponentDescription(
      componentType: kAudioUnitType_Output,
      componentSubType: kAudioUnitSubType_VoiceProcessingIO,
      componentManufacturer: kAudioUnitManufacturer_Apple,
      componentFlags: 0, componentFlagsMask: 0)
    guard let component = AudioComponentFindNext(nil, &description) else { return false }
    var created: AudioUnit?
    guard AudioComponentInstanceNew(component, &created) == noErr, let unit = created else { return false }

    var on: UInt32 = 1
    var off: UInt32 = 0
    let u32 = UInt32(MemoryLayout<UInt32>.size)
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32)
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &on, u32)
    AudioUnitSetProperty(unit, kAudioUnitProperty_ShouldAllocateBuffer, kAudioUnitScope_Output, 1, &off, u32)

    var format = Self.format(rate)
    let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, formatSize)
    AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, formatSize)

    let me = Unmanaged.passUnretained(self).toOpaque()
    let callbackSize = UInt32(MemoryLayout<AURenderCallbackStruct>.size)
    var render = AURenderCallbackStruct(inputProc: renderProc, inputProcRefCon: me)
    AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &render, callbackSize)
    var input = AURenderCallbackStruct(inputProc: inputProc, inputProcRefCon: me)
    AudioUnitSetProperty(
      unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &input, callbackSize)

    // The voice unit sometimes refuses to initialize on the first try; WebRTC retries too.
    var status = AudioUnitInitialize(unit)
    var attempts = 1
    while status != noErr && attempts < 5 {
      Thread.sleep(forTimeInterval: 0.1)
      status = AudioUnitInitialize(unit)
      attempts += 1
    }
    guard status == noErr else {
      Self.log.error("Voice unit failed to initialize: \(status)")
      AudioComponentInstanceDispose(unit)
      return false
    }
    self.unit = unit
    Self.log.info("Voice unit ready at \(self.rate) Hz")
    return true
  }

  private func startUnitIfNeeded() -> Bool {
    guard let unit else { return false }
    if unitRunning { return true }
    let status = AudioOutputUnitStart(unit)
    unitRunning = status == noErr
    if !unitRunning { Self.log.error("Voice unit failed to start: \(status)") }
    return unitRunning
  }

  private func stopUnitIfIdle() {
    guard !isPlaying, !isRecording, let unit, unitRunning else { return }
    AudioOutputUnitStop(unit)
    unitRunning = false
  }

  private func disposeUnit() {
    guard let unit else { return }
    if unitRunning { AudioOutputUnitStop(unit) }
    unitRunning = false
    AudioUnitUninitialize(unit)
    AudioComponentInstanceDispose(unit)
    self.unit = nil
  }

  /// Glasses connecting or disconnecting usually changes the sample rate (Bluetooth calls run
  /// at 16 or 24 kHz), so rebuild the unit and tell WebRTC.
  private func handleRouteChange() {
    let session = AVAudioSession.sharedInstance()
    guard unit != nil, session.sampleRate > 0, session.sampleRate != rate else { return }
    let wasRunning = unitRunning
    disposeUnit()
    guard prepareUnit() else { return }
    delegate?.notifyAudioInputInterrupted()
    delegate?.notifyAudioOutputInterrupted()
    delegate?.notifyAudioInputParametersChange()
    delegate?.notifyAudioOutputParametersChange()
    if wasRunning { _ = startUnitIfNeeded() }
  }

  private func handleInterruption(began: Bool) {
    guard let unit else { return }
    if began {
      if unitRunning { AudioOutputUnitStop(unit) }
      unitRunning = false
    } else if isPlaying || isRecording {
      try? AVAudioSession.sharedInstance().setActive(true)
      delegate?.notifyAudioInputInterrupted()
      delegate?.notifyAudioOutputInterrupted()
      _ = startUnitIfNeeded()
    }
  }

  private static func format(_ rate: Double) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
      mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
      mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
      mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
  }

  // MARK: - Real-time callbacks

  fileprivate func onInput(
    _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ timestamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32
  ) -> OSStatus {
    guard let unit, Int(frames) <= inputCapacity else { return noErr }
    var list = AudioBufferList(
      mNumberBuffers: 1,
      mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 2, mData: inputBuffer))
    let status = AudioUnitRender(unit, flags, timestamp, 1, frames, &list)
    guard status == noErr else { return status }
    tap.mic(inputBuffer, count: Int(frames), hostTime: timestamp.pointee.mHostTime)
    if isRecording, let deliver {
      _ = deliver(flags, timestamp, Int(bus), frames, &list, nil, nil)
    }
    return noErr
  }

  fileprivate func onRender(
    _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ timestamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
    _ data: UnsafeMutablePointer<AudioBufferList>?
  ) -> OSStatus {
    guard let data else { return noErr }
    let buffers = UnsafeMutableAudioBufferListPointer(data)
    var played = false
    if isPlaying, let playout {
      played = playout(flags, timestamp, Int(bus), frames, data) == noErr
    }
    if !played {
      for buffer in buffers { if let d = buffer.mData { memset(d, 0, Int(buffer.mDataByteSize)) } }
    }
    if let samples = buffers.first?.mData?.assumingMemoryBound(to: Int16.self) {
      tap.ai(samples, count: Int(frames), hostTime: timestamp.pointee.mHostTime)
    }
    return noErr
  }
}

private let inputProc: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
  Unmanaged<VoiceAudioDevice>.fromOpaque(refCon).takeUnretainedValue()
    .onInput(flags, timestamp, bus, frames)
}

private let renderProc: AURenderCallback = { refCon, flags, timestamp, bus, frames, data in
  Unmanaged<VoiceAudioDevice>.fromOpaque(refCon).takeUnretainedValue()
    .onRender(flags, timestamp, bus, frames, data)
}

// MARK: - Tap

/// Both sides of the call, captured on the audio thread. Keeps voice levels for the visuals
/// always, and buffers the samples only while a clip is recording, for `ClipRecorder` to drain.
final class AudioTap: @unchecked Sendable {
  struct Levels { var you: Float; var ai: Float }

  /// Set by the audio device; read by the recorder.
  var sampleRate: Double = 48_000
  /// While true the mic side is recorded as silence, matching what the AI hears.
  var micMuted = false

  private let lock = OSAllocatedUnfairLock()
  private let capacity = 48_000 * 4
  private let micRing: UnsafeMutablePointer<Int16>
  private let aiRing: UnsafeMutablePointer<Int16>
  private var micWrite = 0, micCount = 0
  private var aiWrite = 0, aiCount = 0
  private var buffering = false
  private var firstHostTime: UInt64 = 0
  private var youLevel: Float = 0
  private var aiLevel: Float = 0

  init() {
    micRing = .allocate(capacity: capacity)
    aiRing = .allocate(capacity: capacity)
    micRing.initialize(repeating: 0, count: capacity)
    aiRing.initialize(repeating: 0, count: capacity)
  }

  deinit {
    micRing.deallocate()
    aiRing.deallocate()
  }

  /// Smoothed 0...1 voice levels.
  var levels: Levels { lock.withLockUnchecked { Levels(you: youLevel, ai: aiLevel) } }

  func setBuffering(_ on: Bool) {
    lock.withLockUnchecked {
      buffering = on
      micWrite = 0; micCount = 0
      aiWrite = 0; aiCount = 0
      firstHostTime = 0
    }
  }

  func mic(_ samples: UnsafePointer<Int16>, count: Int, hostTime: UInt64) {
    let muted = micMuted
    let level = muted ? 0 : Self.level(samples, count)
    lock.withLockUnchecked {
      youLevel = Self.smooth(youLevel, level)
      guard buffering else { return }
      if firstHostTime == 0 { firstHostTime = hostTime }
      Self.write(samples, count, muted: muted, into: micRing, capacity, &micWrite, &micCount)
    }
  }

  func ai(_ samples: UnsafePointer<Int16>, count: Int, hostTime: UInt64) {
    let level = Self.level(samples, count)
    lock.withLockUnchecked {
      aiLevel = Self.smooth(aiLevel, level)
      guard buffering else { return }
      Self.write(samples, count, muted: false, into: aiRing, capacity, &aiWrite, &aiCount)
    }
  }

  /// Takes everything the mic captured since the last call, with the AI's playout mixed in
  /// sample for sample. Both come from the same unit at the same rate, so they stay aligned.
  /// Returns the samples and the host time of the very first recorded sample.
  func drainMixed() -> (samples: [Int16], firstHostTime: UInt64) {
    lock.withLockUnchecked {
      let n = micCount
      guard n > 0 else { return ([], firstHostTime) }
      var out = [Int16](repeating: 0, count: n)
      let micStart = (micWrite - micCount + capacity) % capacity
      // Playout that ran far ahead of the mic (e.g. the mic restarted) is stale: drop it.
      let maxLead = Int(sampleRate * 0.3)
      if aiCount > n + maxLead { aiCount = n }
      let fromAI = min(aiCount, n)
      let aiStart = (aiWrite - aiCount + capacity) % capacity
      for i in 0..<n {
        let mic = Int32(micRing[(micStart + i) % capacity]) * 13 / 10
        let ai = i < fromAI ? Int32(aiRing[(aiStart + i) % capacity]) : 0
        out[i] = Int16(clamping: mic + ai)
      }
      micCount = 0
      aiCount -= fromAI
      return (out, firstHostTime)
    }
  }

  private static func write(
    _ samples: UnsafePointer<Int16>, _ count: Int, muted: Bool,
    into ring: UnsafeMutablePointer<Int16>, _ capacity: Int, _ write: inout Int, _ stored: inout Int
  ) {
    for i in 0..<count {
      ring[write] = muted ? 0 : samples[i]
      write = (write + 1) % capacity
    }
    stored = min(stored + count, capacity)
  }

  private static func level(_ samples: UnsafePointer<Int16>, _ count: Int) -> Float {
    guard count > 0 else { return 0 }
    var sum: Float = 0
    var i = 0
    while i < count {
      let s = Float(samples[i]) / 32768
      sum += s * s
      i += 2
    }
    let rms = sqrt(sum / Float((count + 1) / 2))
    // Speech sits around -40...-10 dBFS; map that to 0...1.
    let db = 20 * log10(max(rms, 1e-5))
    return min(max((db + 50) / 40, 0), 1)
  }

  private static func smooth(_ old: Float, _ new: Float) -> Float {
    new > old ? old + (new - old) * 0.5 : old + (new - old) * 0.12
  }
}
