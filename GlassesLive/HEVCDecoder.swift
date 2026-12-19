// Adapted from Meta's CameraAccess sample (VideoFrameDecoder.swift, Meta Platforms, Inc.):
// decodes the glasses' compressed HEVC frames, here into NV12 pixel buffers for WebRTC
// instead of UIImages.

import CoreMedia
import CoreVideo
import VideoToolbox
import os

final class HEVCDecoder: @unchecked Sendable {
  private struct State {
    var session: VTDecompressionSession?
    var format: CMFormatDescription?
    var failures = 0
    var awaitingKeyframe = true
  }

  private let state = OSAllocatedUnfairLock(uncheckedState: State())

  /// Returns a decoded frame, or nil while waiting for a keyframe or after a failed decode.
  func decode(_ sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
    guard CMSampleBufferGetDataBuffer(sampleBuffer) != nil,
      let format = CMSampleBufferGetFormatDescription(sampleBuffer)
    else { return nil }
    let isKeyframe = sampleBuffer.isHEVCKeyframe()

    let (session, awaiting) = state.withLockUnchecked { s -> (VTDecompressionSession?, Bool) in
      if let current = s.format, let existing = s.session,
        !CMFormatDescriptionEqual(current, otherFormatDescription: format)
      {
        VTDecompressionSessionInvalidate(existing)
        s = State()
      }
      if let existing = s.session {
        if VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: format) {
          return (existing, s.awaitingKeyframe)
        }
        VTDecompressionSessionInvalidate(existing)
        s = State()
      }
      // Software decoding survives the app going to the background; a hardware session
      // is torn down by iOS and stalls until the next keyframe.
      let spec =
        [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: false]
        as CFDictionary
      let attrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      var created: VTDecompressionSession?
      VTDecompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        formatDescription: format,
        decoderSpecification: spec,
        imageBufferAttributes: attrs as CFDictionary,
        outputCallback: nil,
        decompressionSessionOut: &created)
      s.session = created
      s.format = format
      s.failures = 0
      s.awaitingKeyframe = true
      return (created, true)
    }

    if awaiting && !isKeyframe { return nil }
    guard let session else { return nil }

    // Synchronous decode (no async flag), so the handler runs before this returns.
    nonisolated(unsafe) var output: CVPixelBuffer?
    let status = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil
    ) { status, _, imageBuffer, _, _ in
      if status == noErr, let imageBuffer { output = imageBuffer }
    }

    if status != noErr {
      state.withLockUnchecked { s in
        s.failures += 1
        if s.failures >= 3 {
          if let session = s.session { VTDecompressionSessionInvalidate(session) }
          s = State()
        }
      }
      return nil
    }
    state.withLockUnchecked { s in
      s.failures = 0
      if isKeyframe { s.awaitingKeyframe = false }
    }
    return output
  }

  func reset() {
    state.withLockUnchecked { s in
      if let session = s.session { VTDecompressionSessionInvalidate(session) }
      s = State()
    }
  }
}

extension CMSampleBuffer {
  /// True if any NAL unit is an HEVC keyframe type (BLA 16-18, IDR 19-20, CRA 21).
  /// NAL units are HVCC: a 4-byte big-endian length, then the unit.
  func isHEVCKeyframe() -> Bool {
    guard let data = CMSampleBufferGetDataBuffer(self) else { return false }
    let total = CMBlockBufferGetDataLength(data)
    var offset = 0
    while offset + 4 < total {
      var lengthBE: UInt32 = 0
      guard
        CMBlockBufferCopyDataBytes(data, atOffset: offset, dataLength: 4, destination: &lengthBE)
          == kCMBlockBufferNoErr
      else { break }
      let length = Int(UInt32(bigEndian: lengthBE))
      offset += 4
      guard length > 0, offset + length <= total else { break }
      var header: UInt8 = 0
      guard
        CMBlockBufferCopyDataBytes(data, atOffset: offset, dataLength: 1, destination: &header)
          == kCMBlockBufferNoErr
      else { break }
      let type = (header >> 1) & 0x3F
      if type >= 16 && type <= 21 { return true }
      offset += length
    }
    return false
  }
}
