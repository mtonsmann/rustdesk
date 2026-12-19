import AVFoundation

private func signal(_ rate: Int, _ channels: Int, _ frames: Int) -> AVAudioPCMBuffer {
  let format: AVAudioFormat
  if channels > 2 {
    let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
    format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channelLayout: layout)
  } else {
    format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: UInt32(channels))!
  }
  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames))!
  buffer.frameLength = buffer.frameCapacity
  for i in 0..<frames {
    let sample = Float(0.25 * sin(2 * .pi * 660 * Double(i) / Double(rate)))
    for c in 0..<channels { buffer.floatChannelData![c][i] = sample }
  }
  return buffer
}

private var output = [Float]()
private func rd_ipad_mic_pcm(_ id: Int64, _ samples: UnsafePointer<Float>, _ count: Int32) {
  precondition(id == 42 && count > 0 && count <= 24_000)
  output.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(count)))
}

if CommandLine.arguments.count == 1 {
  for (rate, channels) in [(8_000, 1), (16_000, 1), (44_100, 2), (48_000, 1), (48_000, 9), (96_000, 2)] {
    let input = signal(rate, channels, rate / 10)
    // Voice processing can expose playback references after the microphone.
    for c in 1..<channels {
      for i in 0..<Int(input.frameLength) {
        input.floatChannelData![c][i] = Float(0.5 * sin(2 * .pi * 1_200 * Double(i) / Double(rate)))
      }
    }
    let tap = microphoneTap(input.format, requestID: 42) { fatalError("Conversion failed") }!
    output.removeAll()
    for i in 0..<10 {
      tap(input, AVAudioTime(sampleTime: Int64(i * rate / 10), atRate: Double(rate)))
      precondition(output.count == (i + 1) * 4_800)
    }
    // Ignore the converter's startup transient when counting zero crossings.
    let trimmed = output.dropFirst(960).dropLast(960)
    let cycles = zip(trimmed, trimmed.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
    let frequency = Double(cycles) * 48_000 / Double(trimmed.count)
    let rms = sqrt(output.reduce(0.0) { $0 + Double($1 * $1) } / Double(output.count))
    precondition(abs(frequency - 660) <= 2 && rms > 0.16 && rms < 0.19)
    print("PASS \(rate) Hz × \(channels) → \(output.count) mono samples, \(frequency) Hz, RMS \(rms)")
  }
} else {
  let uid = CommandLine.arguments[1]
  precondition(uid.hasPrefix("BlackHole"))
  let url = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    .appendingPathComponent("tone.caf")
  let buffer = signal(48_000, 2, 48_000)
  try AVAudioFile(forWriting: url, settings: buffer.format.settings).write(from: buffer)
  let player = try AVAudioPlayer(contentsOf: url)
  player.currentDevice = uid
  player.numberOfLoops = -1
  precondition(player.currentDevice == uid && player.play())
  // A cold simulator launch can take nearly a minute. The shell stops this
  // helper as soon as the probe finishes.
  withExtendedLifetime(player) { RunLoop.current.run(until: Date().addingTimeInterval(300)) }
}
