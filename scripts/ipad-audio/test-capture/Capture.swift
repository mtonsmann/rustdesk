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
  DispatchQueue.main.async { Capture.measured(frequency, rms) }
}

@main @MainActor
private struct Capture: App {
  @Environment(\.scenePhase) var phase
  private static var started = false
  private static var callbacks = 0
  private static var stopping = false

  var body: some Scene {
    WindowGroup {
      Text("Checking microphone forwarding").task(id: phase) {
        guard phase == .active, !Self.started else { return }
        Self.started = true
        startForwardedMicrophone(42)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
          Self.finish("FAIL no 660 Hz input in \(Self.callbacks) callbacks")
        }
      }
    }
  }

  static func measured(_ frequency: Double, _ rms: Double) {
    callbacks += 1
    guard !stopping, abs(frequency - 660) < 25, rms > 0.001 else { return }
    stopping = true
    stopForwardedMicrophone(42)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      let stopped = callbacks
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        guard stopped == callbacks, AVAudioSession.sharedInstance().category == .ambient else {
          finish("FAIL microphone did not stop and restore playback")
        }
        finish("PASS \(frequency) Hz, RMS \(rms), stopped after \(callbacks) callbacks")
      }
    }
  }

  static func finish(_ message: String) -> Never {
    let report = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("capture.txt")
    try! (message + "\n").write(to: report, atomically: true, encoding: .utf8)
    exit(0)
  }
}
