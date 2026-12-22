import Foundation
import XCTest
@testable import POVRecorder

final class MonitorFeatureTests: XCTestCase {
    func testVISCASeparatesDelayedCompletionsFromNewPositionAndMoveReplies() throws {
        var read = LensReply(inquiry: true)
        XCTAssertNil(try read.accept([0x90, 0x51]))
        let data = try XCTUnwrap(read.accept([0x90, 0x50, 1, 10, 7, 4]))
        XCTAssertEqual(try LensMotor.decode(data), 6772)
        var move = LensReply(inquiry: false)
        XCTAssertNil(try move.accept([0x90, 0x51]))
        XCTAssertNil(try move.accept([0x90, 0x42]))
        XCTAssertNil(try move.accept([0x90, 0x51]))
        XCTAssertEqual(try move.accept([0x90, 0x52]), Data())
        XCTAssertThrowsError(try move.accept([0x90, 0x61, 0x41]))
    }

    func testLensCoordinatesRoundTripAndFocusStopsFollowZoom() throws {
        XCTAssertEqual(LensMotor.zoom.command(), Data([0x81, 9, 4, 0x47, 0xff]))
        XCTAssertEqual(LensMotor.focus.command(position: 6772), Data([0x81, 1, 4, 0x48, 1, 10, 7, 4, 0xff]))
        XCTAssertEqual(try LensMotor.decode(Data([0, 2, 4, 13])), 589)
        XCTAssertThrowsError(try LensMotor.decode(Data([0, 0x81, 0, 0])))
        XCTAssertThrowsError(try LensMotor.decode(Data([0, 0])))
        XCTAssertEqual(LensScale.focusRange(zoom: 3276, actual: 4500), 2135...6014)
        XCTAssertEqual(LensScale.focusRange(zoom: 16384, actual: 8000), 5676...9583)
        XCTAssertTrue(LensScale.focusRange(zoom: 589, actual: 6772).contains(6772))
    }

    func testPresetsListRemoteSlotsInOrderAndAddressThemById() throws {
        let reply: CameraFields = ["status": "00000", "data": [
            ["id": 3, "focus": 350, "zoom": 100, "desc": "preset3"],
            ["id": 1, "focus": -126, "zoom": 510, "digital_zoom": 170, "desc": "preset1"],
            ["desc": "no id"]
        ]]
        // The remote's three slots always appear, so an empty one can be filled from the app.
        XCTAssertEqual(LensPreset.list(from: reply), [LensPreset(id: 1), LensPreset(id: 2, saved: false), LensPreset(id: 3)])
        XCTAssertEqual(LensPreset.list(from: ["status": "00000"]).map(\.saved), [false, false, false])
        XCTAssertEqual(LensPreset.list(from: ["data": [["id": 7]]]).map(\.id), [1, 2, 3, 7])
        let recall = LensPreset.request(.recall, id: 3)
        XCTAssertEqual(recall["group"] as? String, "ptz")
        XCTAssertEqual(recall["opt"] as? String, "control")
        XCTAssertEqual(recall["opid"] as? Int, 29)
        XCTAssertEqual((recall["data"] as? CameraFields)?["id"] as? Int, 3)
        let save = LensPreset.request(.save, id: 2)
        XCTAssertEqual(save["opid"] as? Int, 26)
        XCTAssertEqual((save["data"] as? CameraFields)?["id"] as? Int, 2)
    }

    func testZoomModeDistinguishesEnabledCropFromActualMagnification() throws {
        var fields: CameraFields = ["digital_zoom": 100, "digital_zoom_min": 100,
                                    "digital_zoom_max": 200, "digital_zoom_enable": 1]
        let wide = try ZoomConfiguration(digital: fields, hybrid: true)
        XCTAssertEqual(wide.mode, .hybrid)
        XCTAssertEqual(wide.activeCrop, 100)
        fields["digital_zoom"] = 135
        let digital = try ZoomConfiguration(digital: fields, hybrid: false)
        XCTAssertEqual(digital.mode, .digital)
        XCTAssertEqual(LensScale.cropLabel(digital.activeCrop), "1.35×")
        fields["digital_zoom_enable"] = 0
        let optical = try ZoomConfiguration(digital: fields, hybrid: true)
        XCTAssertEqual(optical.mode, .optical)
        XCTAssertEqual(optical.activeCrop, 100)
        fields["digital_zoom_max"] = 110
        XCTAssertThrowsError(try ZoomConfiguration(digital: fields, hybrid: false))
    }

    func testTimerTracksCameraAcrossReconnectPauseAndMissingDuration() throws {
        func snapshot(_ state: Int, _ duration: Int?) -> SDRecording {
            SDRecording(index: "sdcard_0", status: state, enable: 1, storageInfo: nil,
                        duration: duration, curr_file_name: "take.mp4")
        }
        XCTAssertNil(RecordingClock(card: snapshot(0, 999999), previous: nil, now: 0))
        let running = try XCTUnwrap(RecordingClock(card: snapshot(1, 3599), previous: nil, now: 10))
        XCTAssertEqual(running.text(at: 11), "1:00:00")
        let paused = try XCTUnwrap(RecordingClock(card: snapshot(2, 3601), previous: running, now: 12))
        XCTAssertEqual(paused.text(at: 25), "1:00:01")
        let missing = try XCTUnwrap(RecordingClock(card: snapshot(1, -1), previous: nil, now: 40))
        XCTAssertEqual(missing.text(at: 43), "~00:03")
    }

    func testIdleCameraReportingPausedKeepsRecordAvailableAndTimerHidden() throws {
        // Captured from the POVZoom while the SD task was disabled.
        for rawStatus in [0, 2, 0, 0, 2, 2, 0] {
            let card = SDRecording(index: "sdcard_0", status: rawStatus, enable: 0,
                                   storageInfo: .init(status: 1, freespace: 12000),
                                   duration: 0, curr_file_name: "previous.mp4")
            XCTAssertTrue(card.isReady)
            XCTAssertFalse(card.canStop)
            XCTAssertFalse(card.isActive)
            XCTAssertEqual(card.statusText, "Ready")
            XCTAssertNil(RecordingClock(card: card, previous: nil, now: 10))
        }
        let paused = SDRecording(index: "sdcard_0", status: 2, enable: 2, storageInfo: nil,
                                 duration: 8, curr_file_name: "current.mp4")
        XCTAssertTrue(paused.canStop)
        XCTAssertEqual(paused.statusText, "Paused")
        let clock = try XCTUnwrap(RecordingClock(card: paused, previous: nil, now: 10))
        XCTAssertEqual(clock.text(at: 15), "00:08")
    }

    func testPeakHoldExpiresEachSpikeIndependently() {
        var hold = StereoPeakHold()
        XCTAssertEqual(hold.update(left: -3, right: -30, at: 0), [-3, -30])
        XCTAssertEqual(hold.update(left: -12, right: -2, at: 1), [-3, -2])
        XCTAssertEqual(hold.update(left: -40, right: -40, at: 2), [-12, -2])
        XCTAssertEqual(hold.update(left: -.infinity, right: -.infinity, at: 4), [-.infinity, -.infinity])
    }

    func testProfileUsesExpirationFromEmbeddedPlistAndRoundsPartialDaysUp() throws {
        let now = Date(timeIntervalSince1970: 100000)
        let expiration = now.addingTimeInterval(86401)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["ExpirationDate": expiration], format: .xml, options: 0)
        let wrapper = Data([0x30, 0x82, 0xff]) + plist + Data([0, 0xff])
        XCTAssertEqual(ProfileExpiration.read(wrapper), expiration)
        XCTAssertEqual(ProfileExpiration.days(until: expiration, now: now), 2)
        XCTAssertEqual(ProfileExpiration.days(until: now, now: expiration), 0)
        XCTAssertNil(ProfileExpiration.read(Data("missing".utf8)))
    }

    func testFilePlaybackUsesTheCameraFileServerOnEitherNetwork() {
        let clip = SDClip(filename: "Audio test.mp4", file_url: "files/sdcard/DCIM/POVZoom/Audio test.mp4", start_time: nil,
                          duration: 57, file_size: 80)
        XCTAssertEqual(clip.playbackURL(host: "170.128.88.1")?.absoluteString,
                       "http://170.128.88.1:8080/files/sdcard/DCIM/POVZoom/Audio%20test.mp4")
        XCTAssertEqual(clip.playbackURL(host: "10.0.0.169")?.port, 8080)
    }

    func testStereoTelemetryDistinguishesSilenceAndFullScale() throws {
        let data = Data(#"{"lVolumeDb":194.0,"rVolumeDb":132.5}"#.utf8)
        let signal = try JSONDecoder().decode(CameraAudioReading.self, from: data)
        XCTAssertGreaterThan(CameraAudioReading.db(signal.lVolumeDb), CameraAudioReading.db(signal.rVolumeDb))
        XCTAssertEqual(CameraAudioReading.db(0), -.infinity)
        XCTAssertEqual(CameraAudioReading.db(32767 * 32767), 0, accuracy: 0.001)
    }

    func testVideoChoicesFollowCameraOutput() {
        let sizes = [["width": 1920, "height": 1080, "desc": "1920*1080"],
                     ["width": 3840, "height": 2160, "desc": "3840*2160"]] as [CameraFields]
        let hd = VideoFormat(fields: ["vo": [["format": "1080p60"]], "resolution_list": sizes])
        let uhd = VideoFormat(fields: ["vo": [["format": "2160p25"]], "resolution_list": sizes])
        XCTAssertEqual(hd.resolutions.count, 1)
        XCTAssertEqual(hd.frameRates, [30,60])
        XCTAssertEqual(uhd.resolutions.count, 2)
        XCTAssertEqual(uhd.frameRates, [25])
    }
}
