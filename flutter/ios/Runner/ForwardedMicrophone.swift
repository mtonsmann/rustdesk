import AVFoundation
import UIKit

@_cdecl("rd_ipad_mic_start")
public func startForwardedMicrophone(_ requestID: Int64) {
  DispatchQueue.main.async { ForwardedMicrophone.start(requestID) }
}

@_cdecl("rd_ipad_mic_stop")
public func stopForwardedMicrophone(_ requestID: Int64) {
  DispatchQueue.main.async { ForwardedMicrophone.stop(requestID) }
}

@MainActor
private final class ForwardedMicrophone: NSObject {
  private static var current: ForwardedMicrophone?
  private let requestID: Int64
  private let session = AVAudioSession.sharedInstance()
  private var engine: AVAudioEngine?
  private var changedCategory = false

  private init(_ requestID: Int64) {
    self.requestID = requestID
  }

  static func start(_ requestID: Int64) {
    if let current = current {
      if current.requestID != requestID {
        rd_ipad_mic_failure(requestID, "Another session is using the microphone.")
      }
      return
    }
    let mic = ForwardedMicrophone(requestID)
    current = mic
    NotificationCenter.default.addObserver(
      mic, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
    guard UIApplication.shared.applicationState == .active else {
      mic.backgrounded()
      return
    }
    // A stop or background event can cancel this request while the system prompt is on screen.
    let completion: @Sendable (Bool) -> Void = { [weak mic] granted in
      DispatchQueue.main.async { mic?.permissionReceived(granted) }
    }
    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission(completionHandler: completion)
    } else {
      mic.session.requestRecordPermission(completion)
    }
  }

  static func stop(_ requestID: Int64) {
    if current?.requestID == requestID { current?.finish() }
  }

  private func permissionReceived(_ granted: Bool) {
    guard Self.current === self else { return }
    guard granted else {
      finish("Allow microphone access in Settings, then try again.")
      return
    }
    guard UIApplication.shared.applicationState != .background else {
      backgrounded()
      return
    }
    do {
      // Video chat mode enables Bluetooth HFP and defaults to the speaker without overriding headsets.
      try session.setCategory(.playAndRecord, mode: .videoChat, options: .mixWithOthers)
      changedCategory = true
      try session.setActive(true)
      guard session.isInputAvailable else {
        finish("No microphone is available.")
        return
      }
      let engine = AVAudioEngine()
      let input = engine.inputNode
      do {
        try input.setVoiceProcessingEnabled(true)
      } catch {
        NSLog("Microphone echo cancellation unavailable: %@", error.localizedDescription)
      }
      let hardware = input.inputFormat(forBus: 0)
      guard hardware.channelCount > 0, hardware.sampleRate > 0 else {
        finish("No microphone is available.")
        return
      }
      let format = input.outputFormat(forBus: 0)
      guard let tap = microphoneTap(format, requestID: requestID, failed: { [weak self] in
        DispatchQueue.main.async { self?.finish("Microphone audio could not be converted.") }
      }) else {
        finish("Unsupported microphone format.")
        return
      }
      input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10),
                       format: nil, block: tap)
      self.engine = engine
      try engine.start()
      let center = NotificationCenter.default
      center.addObserver(self, selector: #selector(audioChanged), name: .AVAudioEngineConfigurationChange,
                         object: engine)
      for name in [
        AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
        AVAudioSession.mediaServicesWereLostNotification, AVAudioSession.mediaServicesWereResetNotification,
      ] {
        center.addObserver(self, selector: #selector(audioChanged), name: name, object: nil)
      }
    } catch {
      finish("Could not start microphone: \(error.localizedDescription)")
    }
  }

  @objc private func backgrounded() {
    finish("Microphone stopped in the background.")
  }

  @objc nonisolated private func audioChanged(_ notification: Notification) {
    let info = notification.userInfo
    if notification.name == AVAudioSession.interruptionNotification,
       info?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue {
      return
    }
    let categoryChange = notification.name == AVAudioSession.routeChangeNotification &&
      info?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.categoryChange.rawValue
    // Never tear down an engine on its own configuration-change queue.
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if categoryChange && self.session.category == .playAndRecord { return }
      self.finish("Microphone interrupted or audio route changed. Tap to restart.")
    }
  }

  private func finish(_ failure: String? = nil) {
    guard Self.current === self else { return }
    Self.current = nil
    NotificationCenter.default.removeObserver(self)
    engine?.stop()
    engine?.inputNode.removeTap(onBus: 0)
    engine = nil
    if changedCategory {
      // CPAL still owns playback. Deactivating the shared session would silence it.
      do {
        try session.setCategory(.ambient, mode: .default)
      } catch {
        NSLog("Failed to restore ambient playback: %@", error.localizedDescription)
      }
    }
    if let failure = failure { rd_ipad_mic_failure(requestID, failure) }
  }
}

private func microphoneTap(_ format: AVAudioFormat, requestID: Int64,
                           failed: @escaping @Sendable () -> Void) -> AVAudioNodeTapBlock? {
  guard format.sampleRate > 0, format.channelCount > 0,
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
        let converter = AVAudioConverter(from: format, to: mono) else { return nil }
  // Voice processing can expose echo-reference channels after the mic.
  // Mixing them down would send remote playback back to the Mac.
  converter.channelMap = [0]
  converter.primeMethod = .none
  var outputBuffer: AVAudioPCMBuffer?
  var remainder = 0.0
  return { input, _ in
    guard input.format == format else { return failed() }
    if input.frameLength == 0 { return }
    // Oversized conversion requests can defer thousands of samples until the next tap.
    let available = Double(input.frameLength) * mono.sampleRate + remainder
    let frames = (available / format.sampleRate).rounded(.down)
    guard frames >= 1, frames <= 24_000 else { return failed() }
    remainder = available - frames * format.sampleRate
    if outputBuffer?.frameCapacity != AVAudioFrameCount(frames) {
      outputBuffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames))
    }
    guard let output = outputBuffer else { return failed() }
    var supplied = false
    let status = converter.convert(to: output, error: nil) { _, flag in
      if supplied {
        flag.pointee = .noDataNow
        return nil
      }
      supplied = true
      flag.pointee = .haveData
      return input
    }
    guard status == .haveData || status == .inputRanDry,
          let samples = output.floatChannelData else { return failed() }
    if output.frameLength > 0 {
      rd_ipad_mic_pcm(requestID, samples[0], Int32(output.frameLength))
    }
  }
}
