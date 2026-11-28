import Foundation
import XCTest
@testable import POVRecorder

final class ClipRepairTests: XCTestCase {
    private func box(_ type: String, _ payload: Data, size: UInt32? = nil) -> Data {
        var data = Data()
        withUnsafeBytes(of: (size ?? UInt32(payload.count + 8)).bigEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: Array(type.utf8))
        return data + payload
    }

    private func largeBox(_ type: String, _ payload: Data, size: UInt64? = nil) -> Data {
        var data = Data()
        withUnsafeBytes(of: UInt32(1).bigEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: Array(type.utf8))
        withUnsafeBytes(of: (size ?? UInt64(payload.count + 16)).bigEndian) { data.append(contentsOf: $0) }
        return data + payload
    }

    private var media: Data { Data((0..<400).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }) }
    private var header: Data { box("ftyp", Data("isom\0\0\0\0isommp41".utf8)) + box("free", Data()) }
    private var index: Data { box("moov", box("mvhd", Data(repeating: 0, count: 100)) + box("trak", Data(repeating: 1, count: 40))) }

    private func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("repair-\(UUID().uuidString).mp4")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testLeavesAWellFormedClipUnchanged() throws {
        let original = header + box("mdat", media) + index
        let url = try file(original)
        XCTAssertEqual(try ClipRepair.repair(fileAt: url), .intact)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testExtendsAShortMediaBoxToTheIndexAtTheEnd() throws {
        // Captured shape: the camera declared an mdat 117,170 bytes shorter than its data.
        let expected = header + box("mdat", media) + index
        let url = try file(header + box("mdat", media, size: UInt32(media.count + 8 - 137)) + index)
        XCTAssertEqual(try ClipRepair.repair(fileAt: url), .repaired)
        XCTAssertEqual(try Data(contentsOf: url), expected)
        XCTAssertEqual(try ClipRepair.repair(fileAt: url), .intact)
    }

    func testRepairsLargeSizeAndOpenEndedMediaBoxes() throws {
        let large = try file(header + largeBox("mdat", media, size: UInt64(media.count)) + index)
        XCTAssertEqual(try ClipRepair.repair(fileAt: large), .repaired)
        XCTAssertEqual(try Data(contentsOf: large), header + largeBox("mdat", media) + index)

        // An mdat of size 0 claims the rest of the file, hiding the index after it.
        let open = try file(header + box("mdat", media, size: 0) + index)
        XCTAssertEqual(try ClipRepair.repair(fileAt: open), .repaired)
        XCTAssertEqual(try Data(contentsOf: open), header + box("mdat", media) + index)
    }

    func testRefusesClipsWithoutACompleteIndex() throws {
        // Captured shape: a take that stopped without an index leaves an open-ended mdat.
        let unfinished = header + box("mdat", media, size: 0)
        let url = try file(unfinished)
        XCTAssertEqual(try ClipRepair.repair(fileAt: url), .unrepairable)
        XCTAssertEqual(try Data(contentsOf: url), unfinished)

        // Index-like bytes inside the media don't count unless the box ends at the end of the file.
        let decoy = media.prefix(100) + index + media.suffix(200)
        let fake = header + box("mdat", decoy, size: 120) + Data(repeating: 0xee, count: 3)
        let fakeURL = try file(fake)
        XCTAssertEqual(try ClipRepair.repair(fileAt: fakeURL), .unrepairable)
        XCTAssertEqual(try Data(contentsOf: fakeURL), fake)
    }

    func testChoosesTheIndexThatEndsTheFile() throws {
        let decoy = media.prefix(100) + index + media.suffix(200)
        let expected = header + box("mdat", decoy) + index
        let url = try file(header + box("mdat", decoy, size: 50) + index)
        XCTAssertEqual(try ClipRepair.repair(fileAt: url), .repaired)
        XCTAssertEqual(try Data(contentsOf: url), expected)
    }
}
