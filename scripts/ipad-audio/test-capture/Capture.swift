import AVFoundation
import SwiftUI

@_cdecl("rd_ipad_mic_failure")
public func captureFailure(_ request: Int64, _ message: UnsafePointer<CChar>) {
  let error = String(cString: message)
  DispatchQueue.main.async { Capture.finish("FAIL \(error)") }
}

@_cdecl("rd_ipad_mic_pcm")
public func capturePCM(_ request: Int64, _ samples: UnsafePointer<Float>, _ count: Int32) {
  precondition(request == 42 && count > 0 && count <= 24_000)
  let input = UnsafeBufferPointer(start: samples, count: Int(count))
  let cycles = zip(input, input.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
  let frequency = Double(cycles) * 48_000 / Double(count)
  let rms = sqrt(input.reduce(0.0) { $0 + Double($1 * $1) } / Double(count))
  // Zero crossings alone cannot distinguish a mixture of both tones.
  func powerShare(_ hz: Double) -> Double {
    var sine = 0.0, cosine = 0.0
    for (i, value) in input.enumerated() {
      let phase = 2 * Double.pi * Double(i) * hz / 48_000
      sine += Double(value) * sin(phase)
      cosine += Double(value) * cos(phase)
    }
    return rms > 0 ? 2 * (sine * sine + cosine * cosine) / pow(Double(count) * rms, 2) : 0
  }
  let mic = powerShare(660), leakage = powerShare(1200), rendered = playback_frames()
  DispatchQueue.main.async {
    Capture.measured(count, frequency, rms, mic, leakage, rendered)
  }
}

@main @MainActor
private struct Capture: App {
  @Environment(\.scenePhase) var phase
  private static var started = false
  private static var callbacks = 0
  private static var stopping = false
  private static var firstMicFrame: UInt64?
  private static var trace = [String]()
  private static var leaked = false
  private static var muted = false

  var body: some Scene {
    WindowGroup {
      Text("Checking microphone forwarding").task(id: phase) {
        guard phase == .active, !Self.started else { return }
        Self.started = true
        do {
          try AVAudioSession.sharedInstance().setCategory(.ambient)
        } catch {
          Self.finish("FAIL setting playback category: \(error)")
        }
        let status = start_playback()
        guard status == 0 else { Self.finish("FAIL RemoteIO startup: \(status)") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
          guard playback_frames() > 4_800 else { Self.finish("FAIL no playback before capture") }
          startForwardedMicrophone(42)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
          Self.finish("FAIL no sustained duplex audio, \(Self.callbacks) mic callbacks, \(playback_frames()) output frames")
        }
      }
    }
  }

  static func measured(_ count: Int32, _ frequency: Double, _ rms: Double, _ mic: Double,
                       _ leakage: Double, _ rendered: UInt64) {
    callbacks += 1
    if callbacks == 1 {
      let audio = AVAudioSession.sharedInstance()
      let route = audio.currentRoute
      trace.append("iPad \(audio.sampleRate) Hz, input \(route.inputs.map(\.portType.rawValue)) " +
                   "× \(audio.inputNumberOfChannels), output \(route.outputs.map(\.portType.rawValue)) " +
                   "× \(audio.outputNumberOfChannels)")
    }
    if callbacks <= 30 || callbacks % 10 == 0 {
      trace.append(String(format: "mic %d n=%d rendered=%llu crossings=%.1f Hz RMS=%.5f 660=%.4f 1200=%.4f",
                          callbacks, count, rendered, frequency, rms, mic, leakage))
    }
    guard !stopping, !muted else { return }
    if rms > 0.001 && leakage >= 0.05 && !leaked {
      // Keep the failure, but compare cold, steady and muted output so an
      // initial transient is distinguishable from continuous feedback.
      leaked = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        muted = true
        trace.append("Muting 1,200 Hz output for diagnosis")
        mute_playback_tone()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
          finish("FAIL playback leaked into microphone: \(leakage)")
        }
      }
    }
    guard !leaked, rms > 0.001, abs(frequency - 660) < 25, mic > 0.5 else {
      firstMicFrame = nil
      return
    }
    guard let first = firstMicFrame else {
      firstMicFrame = rendered
      return
    }
    let during = rendered - first
    guard during >= 24_000 else { return }
    stopping = true
    stopForwardedMicrophone(42)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      let stopped = callbacks
      let restored = playback_frames()
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        guard stopped == callbacks, AVAudioSession.sharedInstance().category == .ambient else {
          finish("FAIL microphone did not stop and restore playback")
        }
        let after = playback_frames() - restored
        guard after >= 24_000 else { finish("FAIL playback stalled after mic stop: \(after) frames") }
        finish("PASS \(frequency) Hz, RMS \(rms), stopped after \(callbacks) callbacks, " +
               "RemoteIO rendered \(during) frames during capture and \(after) after stop")
      }
    }
  }

  static func finish(_ message: String) -> Never {
    let report = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("capture.txt")
    let result = (trace + [message]).joined(separator: "\n") + "\n"
    try! result.write(to: report, atomically: true, encoding: .utf8)
    exit(0)
  }
}
