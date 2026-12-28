import XCTest

final class StreamCandidateFrameTests: XCTestCase {
    func testRejectsNonStreamAndIncompleteHeaders() {
        XCTAssertNil(StreamCandidateFrame.payloadLength(Data("GET ".utf8)))
        XCTAssertNil(StreamCandidateFrame.payloadLength(Data([0, 0, 0])))
        XCTAssertNil(StreamCandidateFrame.payloadLength(Data([0, 0, 0, 0])))
        XCTAssertEqual(StreamCandidateFrame.payloadLength(Data([0, 0, 0, 42])), 42)
    }

    func testRequiresAKnownSenderResponse() {
        let welcome = Data(#"{"type":"welcome","pv":1}"#.utf8)
        XCTAssertTrue(StreamCandidateFrame.isSenderResponse(welcome, payloadLength: welcome.count))
        XCTAssertFalse(StreamCandidateFrame.isSenderResponse(welcome.dropLast(), payloadLength: welcome.count))
        let unrelated = Data(#"{"type":"hello"}"#.utf8)
        XCTAssertFalse(StreamCandidateFrame.isSenderResponse(unrelated, payloadLength: unrelated.count))
    }

    func testAcceptsLegacyAnnexBWithoutBufferingTheWholeKeyframe() {
        let prefix = Data([0, 0, 0, 1, 0x67]) + Data(repeating: 0, count: StreamCandidateFrame.proofLimit - 5)
        XCTAssertTrue(StreamCandidateFrame.isSenderResponse(prefix, payloadLength: 128 * 1024))
        let invalid = Data([0, 0, 0, 1, 0xff])
        XCTAssertFalse(StreamCandidateFrame.isSenderResponse(invalid, payloadLength: invalid.count))
    }

    func testAcceptsVideoWithSenderTimingPrefix() {
        let legacy = Data(#"{"cap":1,"snd":2}"#.utf8) + Data([0, 0, 0, 1, 0x65, 0x12])
        XCTAssertTrue(StreamCandidateFrame.isSenderResponse(legacy, payloadLength: legacy.count))
        let hevc = Data([0, 0, 0, 1, 0x40, 1])
        XCTAssertTrue(StreamCandidateFrame.isSenderResponse(hevc, payloadLength: hevc.count))
    }

}
