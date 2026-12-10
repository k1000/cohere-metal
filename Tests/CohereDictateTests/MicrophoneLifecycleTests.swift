import XCTest
import AVFoundation
@testable import cohere_dictate

final class MicrophoneLifecycleTests: XCTestCase {
    func testStoppingReleasesTheAudioEngineInsteadOfRetainingItsInputGraph() {
        // Constructing the engine does not open its input or request microphone access.
        var recorder: AVAudioEngine? = AVAudioEngine()
        weak var retained = recorder
        XCTAssertNotNil(retained)

        releaseMicrophone(&recorder)

        XCTAssertNil(recorder, "Stopping alone keeps the Bluetooth microphone graph alive.")
        XCTAssertNil(retained, "The next recording must create a fresh engine.")
    }

    func testReleaseIsSafeWhenAlreadyStopped() {
        var recorder: AVAudioEngine?
        releaseMicrophone(&recorder)
        releaseMicrophone(&recorder)
        XCTAssertNil(recorder)
    }
}
