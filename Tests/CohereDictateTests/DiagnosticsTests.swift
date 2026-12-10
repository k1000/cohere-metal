import XCTest
import AVFoundation
@testable import cohere_dictate

final class DiagnosticsTests: XCTestCase {
    func testDiagnosticTranscriptNeverReachesNormalPaste() {
        var received: String?
        var pasted = false
        let destination = DictationDestination.diagnostics { result in received = try? result.get() }
        destination.deliver(.success("test transcript")) { _ in pasted = true }
        XCTAssertEqual(received, "test transcript")
        XCTAssertFalse(pasted)
    }

    func testDiagnosticFailureIsReportedWithoutPasting() {
        var failed = false
        var pasted = false
        let destination = DictationDestination.diagnostics { result in
            if case .failure = result { failed = true }
        }
        destination.deliver(.failure(DictationError("No speech heard"))) { _ in pasted = true }
        XCTAssertTrue(failed)
        XCTAssertFalse(pasted)
    }

    func testNormalSuccessPastesButFailureDoesNot() {
        var pasted: [String] = []
        DictationDestination.focusedApp.deliver(.success("hello")) { pasted.append($0) }
        DictationDestination.focusedApp.deliver(.failure(DictationError("failed"))) { pasted.append($0) }
        XCTAssertEqual(pasted, ["hello"])
    }

    func testTestFileIsConvertedTo16kMonoWithoutLoadingModel() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                               channels: 2, interleaved: false))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
            buffer.frameLength = 48000
            for channel in 0..<2 {
                buffer.floatChannelData![channel].initialize(repeating: 0.1, count: 48000)
            }
            try file.write(from: buffer)
        }
        let samples = try readDiagnosticAudio(url)
        XCTAssertEqual(samples.count, 16000, accuracy: 16)
        XCTAssertEqual(samples.dropFirst(100).first ?? 0, 0.1, accuracy: 0.01)
    }

    func testEmptyTestFileFailsClearly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        do { _ = try AVAudioFile(forWriting: url, settings: format.settings) }
        XCTAssertThrowsError(try readDiagnosticAudio(url)) { error in
            XCTAssertTrue(error.localizedDescription.contains("nonempty"))
        }
    }

    func testMissingAndOverlongTestFilesFailClearly() throws {
        XCTAssertThrowsError(try readDiagnosticAudio(URL(fileURLWithPath: "/nonexistent/cohere-test.wav")))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000 * 31))
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].initialize(repeating: 0, count: Int(buffer.frameLength))
            try file.write(from: buffer)
        }
        XCTAssertThrowsError(try readDiagnosticAudio(url)) { error in
            XCTAssertTrue(error.localizedDescription.contains("30 seconds"))
        }
    }
}
