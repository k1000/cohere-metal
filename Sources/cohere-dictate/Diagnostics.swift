import AVFoundation

struct DictationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The destination is captured before recording; closing diagnostics must never turn a test into normal dictation.
enum DictationDestination {
    case focusedApp
    case diagnostics((Result<String, Error>) -> Void)

    var isDiagnostic: Bool {
        if case .diagnostics = self { return true }
        return false
    }

    func deliver(_ result: Result<String, Error>, paste: (String) -> Void) {
        switch self {
        case .diagnostics(let completion): completion(result)
        case .focusedApp:
            if case .success(let text) = result { paste(text) }
        }
    }
}

/// Bounded local test input: no downloads, speech generation or LLM, and at most 30 seconds in memory.
func readDiagnosticAudio(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let duration = Double(file.length) / file.processingFormat.sampleRate
    guard duration > 0, duration <= 30 else { throw DictationError("Choose a nonempty audio file of at most 30 seconds.") }
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    guard let converter = AVAudioConverter(from: file.processingFormat, to: target),
          let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
          let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) else {
        throw DictationError("Cannot convert this file to 16 kHz mono audio.")
    }
    converter.downmix = true
    var samples: [Float] = []
    var finished = false
    var readError: Error?
    while true {
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if finished { state.pointee = .endOfStream; return nil }
            do { try file.read(into: input) } catch {
                if file.framePosition < file.length { readError = error }
                finished = true
            }
            if finished || input.frameLength == 0 { finished = true; state.pointee = .endOfStream; return nil }
            state.pointee = .haveData
            return input
        }
        if let readError { throw readError }
        if let error { throw error }
        if status == .error { throw DictationError("Audio conversion failed.") }
        samples.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        guard samples.count <= 16000 * 30 else { throw DictationError("Choose an audio file of at most 30 seconds.") }
        if status == .endOfStream { return samples }
    }
}
