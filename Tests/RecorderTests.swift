import Foundation
import XCTest
@testable import POVRecorder

private final class CameraStub: URLProtocol {
    static var handle: ((URLRequest) throws -> String)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let json = try Self.handle!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

@MainActor
final class RecorderTests: XCTestCase {
    func testDetectsCameraHotspotFromPhoneAddress() async {
        XCTAssertEqual(CameraNetwork.detected(from: in_addr(s_addr: inet_addr("170.128.88.24"))), .hotspot)
        XCTAssertEqual(CameraNetwork.detected(from: in_addr(s_addr: inet_addr("10.0.0.24"))), .home)
        XCTAssertEqual(CameraNetwork.detected(from: nil), .home)
    }

    private func stub(_ handler: @escaping (URLRequest) throws -> String) -> URLSession {
        CameraStub.handle = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CameraStub.self]
        return URLSession(configuration: config)
    }

    nonisolated private static func body(_ request: URLRequest) throws -> CameraFields {
        if let data = request.httpBody { return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? CameraFields) }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? CameraFields)
    }

    func testFixed4KVerifiesEncoderReadbackWithoutReplayingAWrite() async throws {
        for applies in [true, false] {
            var writes = 0
            var readsAfterWrite = 0
            let session = stub { request in
                let body = try Self.body(request)
                if body["opt"] as? String == "get_ndi_info" {
                    return #"{"status":"00000","data":{"activate":1,"switch":0,"machinename":"POV","mode_id":1,"groups":"Public"}}"#
                }
                if request.url?.path == "/record" {
                    return #"{"status":"00000","data":[{"index":"sdcard_0","status":2,"enable":0}]}"#
                }
                if request.url?.query?.contains("setinfo") == true {
                    writes += 1
                    let encoders = try XCTUnwrap(body["venc"] as? [CameraFields])
                    XCTAssertEqual(encoders[0]["width"] as? Int, 3840)
                    XCTAssertEqual(encoders[0]["height"] as? Int, 2160)
                    XCTAssertEqual(encoders[0]["mode"] as? Int, 0)
                    XCTAssertEqual(encoders[0]["other"] as? Int, 71)
                    XCTAssertEqual(encoders[1]["width"] as? Int, 640)
                    XCTAssertEqual(encoders[1]["framerate"] as? Int, 15)
                    XCTAssertEqual(encoders[2]["desc"] as? String, "snapshot")
                    throw URLError(.networkConnectionLost)
                }
                if writes > 0 { readsAfterWrite += 1 }
                let changed = applies && readsAfterWrite >= 2
                return #"{"status":"00000","all":{"vo":[{"format":"2160p30"}],"resolution_list":[{"width":3840,"height":2160,"desc":"3840*2160"}],"venc":[{"stream_id":0,"mode":1,"framerate":30,"width":\#(changed ? 3840 : 1920),"height":\#(changed ? 2160 : 1080),"other":71},{"stream_id":1},{"stream_id":2,"desc":"snapshot"}]}}"#
            }
            do {
                try await CameraAPI(host: "camera.test", session: session).changeVideo("resolution", value: 38402160)
                XCTAssertTrue(applies)
            } catch {
                XCTAssertFalse(applies)
                XCTAssertTrue(error.localizedDescription.contains("1920 × 1080"))
            }
            XCTAssertEqual(writes, 1)
        }
    }

    func testRestartBlockedWhileRecordingAndAcceptsFirmwareRebootStatus() async throws {
        for enabled in [0, 1] {
            var commands = 0
            let session = stub { request in
                if request.url?.path == "/record" {
                    return #"{"status":"00000","data":[{"index":"sdcard_0","status":2,"enable":\#(enabled)}]}"#
                }
                let body = try Self.body(request)
                XCTAssertEqual(body["opt"] as? String, "set_reboot_info")
                XCTAssertEqual((body["data"] as? CameraFields)?["command"] as? String, "reboot")
                commands += 1
                return #"{"status":"00010","rsp":"succeed"}"#
            }
            do { try await CameraAPI(host: "camera.test", session: session).restartCamera(); XCTAssertEqual(enabled, 0) }
            catch { XCTAssertEqual(enabled, 1); XCTAssertTrue(error.localizedDescription.contains("Stop the SD recording")) }
            XCTAssertEqual(commands, enabled == 0 ? 1 : 0)
        }
    }

    func testNDIRespectsActiveOutgoingStreams() async throws {
        for sending in [0, 1] {
            var commands = 0
            let session = stub { request in
                let body = try Self.body(request)
                if body["opt"] as? String == "get_ndi_info" {
                    return #"{"status":"00000","data":{"activate":1,"mode_id":1,"machinename":"POV","groups":"Public","switch":0}}"#
                }
                if body["group"] as? String == "getStreamStatus" {
                    return #"{"status":"00000","publish_status":[{"index":1,"name":"Stage","protocol":"RTMP","switch":\#(sending)}]}"#
                }
                commands += 1
                XCTAssertEqual(body["opt"] as? String, "ndi_switch")
                XCTAssertEqual((body["data"] as? CameraFields)?["switch"] as? Int, 1)
                return #"{"status":"00000"}"#
            }
            do { try await CameraAPI(host: "camera.test", session: session).switchNDI(true); XCTAssertEqual(sending, 0) }
            catch { XCTAssertEqual(sending, 1) }
            XCTAssertEqual(commands, sending == 1 ? 0 : 1)
        }
    }

    private var ndiFixture: CameraFields { [
        "activate": 1, "switch": 0, "mode_id": 1, "machinename": "POV", "groups": "Public",
        "discovery_enable": 0, "discovery": "", "other": "keep",
        "multicast": ["enable": 0, "ttl": 1, "netprefix": "239.255.0.0", "netmask": "255.255.0.0", "other": 77]
    ] }

    private func ndiAPI(_ state: @escaping () -> CameraFields, write: @escaping (CameraFields) throws -> Void) -> CameraAPI {
        CameraAPI(host: "camera.test", session: stub { request in
            let body = try Self.body(request)
            XCTAssertEqual(request.url?.path, "/video")
            if body["opt"] as? String == "get_ndi_info" {
                return String(decoding: try JSONSerialization.data(withJSONObject: ["status": "00000", "data": state()]), as: UTF8.self)
            }
            XCTAssertEqual(body["opt"] as? String, "set_ndi_info")
            try write(XCTUnwrap(body["data"] as? CameraFields))
            return #"{"status":"00000"}"#
        })
    }

    func testAdvancedNDIRoundTripPreservesConcurrentEditsAndConfirmsLostReply() async throws {
        var camera = ndiFixture
        var writes = 0, reads = 0
        let api = ndiAPI({
            reads += 1
            return camera
        }, write: { sent in
            writes += 1
            XCTAssertEqual(sent["groups"] as? String, "External")
            XCTAssertEqual(sent["other"] as? String, "keep")
            XCTAssertEqual(sent["switch"] as? Int, 0)
            let multicast = try XCTUnwrap(sent["multicast"] as? CameraFields)
            XCTAssertEqual(multicast["other"] as? Int, 77)
            XCTAssertEqual(multicast["netmask"] as? String, "255.255.255.0")
            camera = sent
            throw URLError(.networkConnectionLost)
        })
        let original = try await api.ndiSender()
        var draft = original
        draft.machinename = " Stage Camera "
        draft.mode_id = 4
        draft.multicast?.enable = 1
        draft.multicast?.ttl = 3
        draft.multicast?.netprefix = "239.2.3.0"
        draft.discovery_enable = 1
        draft.discovery = "10.0.0.2, 10.0.0.3"
        camera["groups"] = "External"
        var multicast = try XCTUnwrap(camera["multicast"] as? CameraFields)
        multicast["netmask"] = "255.255.255.0"
        camera["multicast"] = multicast
        try await api.saveNDI(original: original, draft: draft)
        XCTAssertGreaterThanOrEqual(reads, 3)
        XCTAssertEqual(writes, 1)
        let confirmed = try await api.ndiSender()
        XCTAssertEqual(confirmed.machinename, "Stage Camera")
        XCTAssertEqual(confirmed.formatLabel, "Live")
        XCTAssertEqual(confirmed.multicast?.ttl, 3)
        XCTAssertEqual(confirmed.multicast?.enable, 1)
        XCTAssertEqual(confirmed.multicast?.netprefix, "239.2.3.0")
        XCTAssertEqual(confirmed.discovery_enable, 1)
        XCTAssertEqual(confirmed.discovery, "10.0.0.2,10.0.0.3")
    }

    func testNDIRejectsInvalidAdvancedSettingsAndConflictingEdits() async throws {
        var camera = ndiFixture
        let api = ndiAPI({ camera }, write: { _ in XCTFail("Invalid or conflicting settings reached the camera") })
        let original = try await api.ndiSender()
        for i in 0..<6 {
            var draft = original
            switch i {
            case 0: draft.multicast?.netprefix = "10.0.0.169"
            case 1: draft.multicast?.netmask = "255.0.255.0"
            case 2: draft.multicast?.ttl = 6
            case 3: draft.discovery_enable = 1
            case 4: draft.discovery = "10.0.0.2,bad"
            default:
                draft.machinename = "Take"
                camera["machinename"] = "Other operator"
            }
            do { try await api.saveNDI(original: original, draft: draft); XCTFail("Expected edit to fail") }
            catch is CameraSettingError { }
        }
    }

    func testNDIWriteMustBeConfirmedByReadback() async throws {
        let state = ndiFixture
        var writes = 0
        let api = ndiAPI({ state }, write: { _ in writes += 1 })
        let original = try await api.ndiSender()
        var draft = original
        draft.multicast?.ttl = 4
        do { try await api.saveNDI(original: original, draft: draft); XCTFail("Camera ignored the write") }
        catch { XCTAssertTrue(error.localizedDescription.contains("has not confirmed")) }
        XCTAssertEqual(writes, 1)
    }

    func testDisableNDISendsOnlyTheSenderSwitch() async throws {
        var writes = 0
        let session = stub { request in
            XCTAssertEqual(request.url?.path, "/video")
            let body = try Self.body(request)
            if body["opt"] as? String == "get_ndi_info" {
                return #"{"status":"00000","data":{"activate":1,"mode_id":1,"machinename":"POV","groups":"Public","switch":1}}"#
            }
            writes += 1
            XCTAssertEqual(body["opt"] as? String, "ndi_switch")
            XCTAssertEqual((body["data"] as? CameraFields)?["switch"] as? Int, 0)
            return #"{"status":"00000"}"#
        }
        try await CameraAPI(host: "camera.test", session: session).switchNDI(false)
        XCTAssertEqual(writes, 1)
    }

    func testSubEncoderEditPreservesMainAndSnapshot() async throws {
        var writes = 0, bitrate = 6_000_000
        let session = stub { request in
            let body = try Self.body(request)
            if request.url?.path == "/record" { return #"{"status":"00000","data":[]}"# }
            if body["opt"] as? String == "get_ndi_info" { return #"{"status":"00004","rsp":"error"}"# }
            if let encoders = body["venc"] as? [CameraFields] {
                writes += 1
                XCTAssertEqual(encoders.compactMap { $0["stream_id"] as? Int }, [1, 2, 0])
                XCTAssertEqual(encoders[1]["width"] as? Int, 500)
                XCTAssertEqual(encoders[2]["bitrate"] as? Int, 20_000_000)
                bitrate = try XCTUnwrap(encoders[0]["bitrate"] as? Int)
                return #"{"status":"00000"}"#
            }
            return #"{"status":"00000","all":{"vo":[{"format":"1080p30"}],"venc":[{"stream_id":1,"bitrate":\#(bitrate)},{"stream_id":2,"width":500},{"stream_id":0,"bitrate":20000000}]}}"#
        }
        try await CameraAPI(host: "camera.test", session: session).changeVideo("bitrate", value: 3_200_000, stream: .sub)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(bitrate, 3_200_000)
    }

    func testSubEncoderChoicesRespectActiveNDIProfile() {
        let format = VideoFormat(fields: [
            "vo": [["format": "1080p30"]],
            "resolution_list": [["desc": "640*360", "width": 640, "height": 360], ["desc": "1280*720", "width": 1280, "height": 720]],
            "venc": [["stream_id": 0, "height": 1080], ["stream_id": 1, "ndi_bitrate_pre": 100, "bitrate": 6000000]]
        ])
        XCTAssertEqual(format.choices(.resolution, stream: .sub, ndiMode: nil), [6400360, 12800720])
        XCTAssertEqual(format.choices(.resolution, stream: .sub, ndiMode: 4), [6400360])
        XCTAssertTrue(format.choices(.resolution, stream: .sub, ndiMode: 3).isEmpty)
        XCTAssertTrue(format.choices(.framerate, stream: .sub, ndiMode: 3).isEmpty)
        XCTAssertTrue(format.choices(.ndiQuality, stream: .sub, ndiMode: 3).contains(125))
        XCTAssertTrue(format.choices(.bitrate, stream: .sub, ndiMode: 4).contains(6000000))
    }

    func testSRTEditPreservesOtherSettingsAndWANCreationStartsDisabled() async throws {
        var commands: [String] = []
        let session = stub { request in
            let body = try Self.body(request)
            if body["group"] as? String == "get_local_server" {
                return #"{"status":"00000","data":{"srt":[{"switch":0,"hostname":"0.0.0.0","letency_ms":1000}]}}"#
            }
            let group = try XCTUnwrap(body["group"] as? String)
            let data = try XCTUnwrap(body["data"] as? CameraFields)
            commands.append(group)
            if group == "set_srt_local_info" {
                XCTAssertEqual(data["port"] as? Int, 9000)
                XCTAssertEqual(data["letency_ms"] as? Int, 1000)
                XCTAssertEqual(data["streamId"] as? String, "player/main/av")
            } else {
                XCTAssertEqual(data["switch"] as? Int, 0)
                XCTAssertEqual(data["protocol"] as? String, "RTMP")
            }
            return #"{"status":"00000"}"#
        }
        let api = CameraAPI(host: "camera.test", session: session)
        try await api.saveSRT(port: 9000, streamID: "player/main/av", passphrase: "", keyLength: 32)
        try await api.addDestination(name: "Stage", url: "rtmps://stage.test/live", key: "mock")
        XCTAssertEqual(commands, ["set_srt_local_info", "publish"])
    }

    /// A camera with the POVZoom's tally record. It changes only through the two commands its
    /// web interface sends. `recording` sets the SD task state the camera reports.
    private final class TallyCamera {
        var tally: CameraFields = ["switch": 0, "mode_id": 4, "color_id": 2,
                                   "mode_list": ["AUTO", "MANUAL", "Tally", "Game", "Recoder"],
                                   "color_list": ["OFF", "RED", "GREEN", "BLUE"]]
        var recording = false
        var applies = true
        var commands: [String] = []
        private func manual(_ color: Int) -> Bool {
            tally["switch"] as? Int == 1 && tally["mode_id"] as? Int == 1 && tally["color_id"] as? Int == color
        }
        var isDark: Bool { manual(0) }
        var isRed: Bool { manual(1) }
        var isGreen: Bool { manual(2) }

        func reply(_ request: URLRequest, body: CameraFields) throws -> String {
            if request.url?.path == "/record" {
                let n = recording ? 1 : 0
                return #"{"status":"00000","data":[{"index":"sdcard_0","status":\#(n),"enable":\#(n)}]}"#
            }
            XCTAssertEqual(request.url?.path, "/system")
            XCTAssertEqual(body["group"] as? String, "tally_led")
            let opt = try XCTUnwrap(body["opt"] as? String)
            commands.append(opt)
            switch opt {
            case "get_tally_led_info":
                let reply: CameraFields = ["status": "00000", "rsp": "succeed", "data": tally]
                return String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
            case "set_tally_led_switch":
                let data = try XCTUnwrap(body["data"] as? CameraFields)
                if applies { tally["switch"] = try XCTUnwrap(data["switch"] as? Int) }
            case "set_tally_led_info":
                let data = try XCTUnwrap(body["data"] as? CameraFields)
                XCTAssertEqual(data["color_list"] as? [String], ["OFF", "RED", "GREEN", "BLUE"])
                if applies { tally = data }
            default:
                XCTFail("Unexpected tally command \(opt)")
            }
            return #"{"status":"00000","rsp":"succeed"}"#
        }
    }

    private func session(for camera: TallyCamera) -> URLSession {
        stub { request in try camera.reply(request, body: Self.body(request)) }
    }

    func testRecordingTallyUsesManualRedAndOff() async throws {
        let camera = TallyCamera()
        let api = CameraAPI(host: "camera.test", session: session(for: camera))
        let before = try await api.tallyLight()
        XCTAssertTrue(before.supports(.red) && before.supports(.green))
        XCTAssertFalse(before.shows(.red) || before.shows(.off))

        let lit = try await api.setTally(.red)
        XCTAssertTrue(lit.shows(.red))
        XCTAssertTrue(camera.isRed)
        XCTAssertEqual(camera.commands, ["get_tally_led_info", "get_tally_led_info", "set_tally_led_switch",
                                         "set_tally_led_info", "get_tally_led_info"])

        camera.commands = []
        try await api.setTally(.off)
        XCTAssertTrue(camera.isDark)
        XCTAssertEqual(camera.commands, ["get_tally_led_info", "set_tally_led_info", "get_tally_led_info"])

        // Already showing the requested state: read only.
        camera.commands = []
        try await api.setTally(.off)
        XCTAssertEqual(camera.commands, ["get_tally_led_info"])
    }

    func testIgnoredTallyChangeIsReported() async throws {
        let camera = TallyCamera()
        camera.applies = false
        do {
            try await CameraAPI(host: "camera.test", session: session(for: camera)).setTally(.red)
            XCTFail("An ignored tally write should not succeed")
        } catch let error as CameraSettingError {
            XCTAssertEqual(error.message, "The camera didn't apply the tally light change.")
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<60 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
    }

    func testRedTallyFollowsConfirmedRecordingOnlyWhenEnabled() async throws {
        let camera = TallyCamera()
        let recorder = Recorder(session: session(for: camera))
        let polling = Task { await recorder.monitor("camera.test") }
        defer { polling.cancel() }

        // Off by default: the camera's tally setting is left alone.
        try await waitFor { recorder.card != nil }
        camera.recording = true
        try await waitFor { recorder.card?.isActive == true }
        XCTAssertFalse(camera.commands.contains { $0.hasPrefix("set_") })

        recorder.setTallyOptions(redWhileRecording: true, greenWhileConnected: false)
        try await waitFor { camera.isRed }
        XCTAssertTrue(camera.isRed)

        camera.recording = false
        try await waitFor { camera.isDark }
        XCTAssertTrue(camera.isDark)

        camera.recording = true
        try await waitFor { camera.isRed }
        XCTAssertTrue(camera.isRed)
        // A recording continues without the app, so leaving the app keeps red on.
        await recorder.setForeground(false)
        XCTAssertTrue(camera.isRed)
        // Switching the option off mid-take leaves the LED dark rather than stuck red.
        recorder.setTallyOptions(redWhileRecording: false, greenWhileConnected: false)
        try await waitFor { camera.isDark }
        XCTAssertTrue(camera.isDark)
        XCTAssertNil(recorder.tallyNotice)
    }

    func testGreenTallyShowsConnectionAndSwitchesOffWhenLeaving() async throws {
        let camera = TallyCamera()
        let recorder = Recorder(session: session(for: camera))
        recorder.setTallyOptions(redWhileRecording: true, greenWhileConnected: true)
        let polling = Task { await recorder.monitor("camera.test") }
        defer { polling.cancel() }

        try await waitFor { camera.isGreen }
        XCTAssertTrue(camera.isGreen)
        camera.recording = true
        try await waitFor { camera.isRed }
        XCTAssertTrue(camera.isRed)
        camera.recording = false
        try await waitFor { camera.isGreen }
        XCTAssertTrue(camera.isGreen)

        // Leaving the app (including the app switcher) switches green off, and polling keeps it off.
        await recorder.setForeground(false)
        XCTAssertTrue(camera.isDark)
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(camera.isDark)
        await recorder.setForeground(true)
        try await waitFor { camera.isGreen }
        XCTAssertTrue(camera.isGreen)

        // Green alone stays green during a take.
        recorder.setTallyOptions(redWhileRecording: false, greenWhileConnected: true)
        camera.recording = true
        try await waitFor { camera.isGreen }
        XCTAssertTrue(camera.isGreen)
    }

    func testLANAndPreviewAddresses() throws {
        var lan = CameraLAN(ip: "10.0.0.45", subnetmask: "255.255.255.0", gateway: "10.0.0.1", dns1: "", dns2: "", ip_dhcp_switch: 0)
        XCTAssertTrue(lan.valid)
        lan.subnetmask = "255.0.255.0"
        XCTAssertFalse(lan.valid)
        XCTAssertEqual(LocalFeeds.address("rtsp://10.0.0.169:8554/sub/av", on: "170.128.88.1")?.absoluteString,
                       "rtsp://170.128.88.1:8554/sub/av")
        XCTAssertEqual(CameraAPI.minutesRemaining(freeMiB: 1200, bitsPerSecond: 12_000_000), 13)
        XCTAssertEqual([0, 42, 60, 1406].map(CameraAPI.timeLeftText), ["~0 min", "~42 min", "~1 h", "~23 h 26 min"])
    }

    func testExposureChangePreservesOtherCameraSettings() async throws {
        var writes = 0
        let session = stub { request in
            XCTAssertEqual(request.url?.path, "/camera")
            if request.url?.query?.contains("getinfo") == true {
                return #"{"status":"00000","data":{"gain":3,"mode":{"selected_id":0,"mode_list":["Auto","Manual"]},"future_field":"keep"}}"#
            }
            let input = try XCTUnwrap(request.httpBodyStream)
            input.open()
            defer { input.close() }
            var bytes = [UInt8](repeating: 0, count: 2048)
            let count = input.read(&bytes, maxLength: bytes.count)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes.prefix(count))) as? CameraFields)
            let data = try XCTUnwrap(body["data"] as? CameraFields)
            XCTAssertEqual(body["opt"] as? String, "set_exposure_info")
            XCTAssertEqual(data["gain"] as? Int, 3)
            XCTAssertEqual(data["future_field"] as? String, "keep")
            XCTAssertEqual((data["mode"] as? CameraFields)?["selected_id"] as? Int, 1)
            writes += 1
            return #"{"status":"00000","rsp":"succeed"}"#
        }
        try await CameraAPI(host: "camera.test", session: session).changeSetting(.exposure, key: "mode", value: 1)
        XCTAssertEqual(writes, 1)
    }

    func testGainLimitChangeWritesNumberAndKeepsExposureMode() async throws {
        var writes = 0
        let session = stub { request in
            if request.url?.query?.contains("getinfo") == true {
                return #"{"status":"00000","data":{"gain":0,"gain_limit":16,"mode":{"selected_id":0,"mode_list":["Auto","Manual"]}}}"#
            }
            let input = try XCTUnwrap(request.httpBodyStream)
            input.open()
            defer { input.close() }
            var bytes = [UInt8](repeating: 0, count: 2048)
            let count = input.read(&bytes, maxLength: bytes.count)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes.prefix(count))) as? CameraFields)
            let data = try XCTUnwrap(body["data"] as? CameraFields)
            XCTAssertEqual(body["opt"] as? String, "set_exposure_info")
            XCTAssertEqual(data["gain_limit"] as? Int, 6)
            XCTAssertEqual(data["gain"] as? Int, 0)
            XCTAssertEqual((data["mode"] as? CameraFields)?["selected_id"] as? Int, 0)
            writes += 1
            return #"{"status":"00000","rsp":"succeed"}"#
        }
        try await CameraAPI(host: "camera.test", session: session).changeSetting(.exposure, key: "gain_limit", value: 6)
        XCTAssertEqual(writes, 1)
    }

    func testChangingVideoDuringRecordingNeverSendsEncoderRequest() async throws {
        let session = stub { request in
            XCTAssertEqual(request.url?.path, "/record")
            XCTAssertTrue(request.url?.query?.contains("getinfo") == true)
            return #"{"status":"00000","data":[{"index":"sdcard_0","enable":1,"status":1}]}"#
        }
        do {
            try await CameraAPI(host: "camera.test", session: session).changeVideo("framerate", value: 60)
            XCTFail("Format change should wait for recording to stop")
        } catch { XCTAssertEqual(error.localizedDescription, "Stop recording to change the video format.") }
    }

    func testMissingCard() async throws {
        let session = stub { _ in #"{"rsp":"succeed","status":"00000","data":[]}"# }
        let result = try await CameraAPI(host: "camera.test", session: session).readCard()
        XCTAssertNil(result)
    }

    func testDeleteTargetsOneListedSDClipWhileAnotherIsRecording() async throws {
        let clip = SDClip(filename: "Take 1.mp4", file_url: "files/sdcard/DCIM/POVZoom/Take 1.mp4",
                          start_time: nil, duration: 12, file_size: 15, case_num: -1)
        var deletions = 0
        let session = stub { request in
            XCTAssertEqual(request.url?.path, "/record")
            if request.url?.query?.contains("getinfo") == true {
                return #"{"status":"00000","data":[{"index":"sdcard_0","status":1,"enable":1,"curr_file_name":"current.mp4"}]}"#
            }
            let input = try XCTUnwrap(request.httpBodyStream)
            input.open()
            defer { input.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            let count = input.read(&buffer, maxLength: buffer.count)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(buffer.prefix(count))) as? CameraFields)
            XCTAssertEqual(body["group"] as? String, "record")
            XCTAssertEqual(body["opt"] as? String, "del_record_file")
            let data = try XCTUnwrap(body["data"] as? CameraFields)
            XCTAssertEqual(data["filename"] as? String, clip.filename)
            XCTAssertEqual(data["file_url"] as? String, clip.file_url)
            XCTAssertEqual(data["storage_id"] as? Int, 0)
            XCTAssertEqual(data["case_num"] as? Int, 0)
            deletions += 1
            return #"{"status":"00000","rsp":"succeed"}"#
        }
        var confirmed = [String]()
        try await CameraAPI(host: "camera.test", session: session).deleteClips([clip]) { confirmed.append($0.id) }
        XCTAssertEqual(deletions, 1)
        XCTAssertEqual(confirmed, [clip.id])
    }

    func testSelectedFilesDeleteInOrderAndStopOnLostAcknowledgement() async throws {
        let clips = ["a.mp4", "b.mp4", "c.mp4"].map {
            SDClip(filename: $0, file_url: "files/sdcard/\($0)", start_time: nil, duration: 5, file_size: 7)
        }
        for loseReply in [false, true] {
            var commands = [String]()
            var cardReads = 0
            let session = stub { request in
                if request.url?.query?.contains("getinfo") == true {
                    cardReads += 1
                    return #"{"status":"00000","data":[{"index":"sdcard_0","status":0,"enable":0}]}"#
                }
                let input = try XCTUnwrap(request.httpBodyStream)
                input.open()
                defer { input.close() }
                var bytes = [UInt8](repeating: 0, count: 1024)
                let count = input.read(&bytes, maxLength: bytes.count)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes.prefix(count))) as? CameraFields)
                let data = try XCTUnwrap(body["data"] as? CameraFields)
                commands.append(try XCTUnwrap(data["filename"] as? String))
                if loseReply && commands.count == 2 { throw URLError(.networkConnectionLost) }
                return #"{"status":"00000","rsp":"succeed"}"#
            }
            var confirmed = [String]()
            do {
                try await CameraAPI(host: "camera.test", session: session).deleteClips(clips) {
                    confirmed.append($0.filename)
                }
                XCTAssertFalse(loseReply)
            } catch {
                XCTAssertTrue(loseReply)
            }
            XCTAssertEqual(commands, loseReply ? ["a.mp4", "b.mp4"] : clips.map(\.filename))
            XCTAssertEqual(confirmed, loseReply ? ["a.mp4"] : clips.map(\.filename))
            XCTAssertEqual(cardReads, commands.count)
        }
    }

    func testRateLimitedDeleteRechecksForAnActiveRecordingBeforeRetrying() async throws {
        let clip = SDClip(filename: "take.mp4", file_url: "files/sdcard/take.mp4",
                          start_time: nil, duration: 5, file_size: 7)
        var commands = 0
        let session = stub { request in
            if request.url?.query?.contains("getinfo") == true {
                let active = commands == 0 ? 0 : 1
                return #"{"status":"00000","data":[{"index":"sdcard_0","status":\#(active),"enable":\#(active),"curr_file_name":"take.mp4"}]}"#
            }
            commands += 1
            return #"{"status":"00009","rsp":"error"}"#
        }
        do {
            try await CameraAPI(host: "camera.test", session: session).deleteClips([clip]) { _ in
                XCTFail("An active recording was reported as deleted")
            }
            XCTFail("The active recording should be protected")
        } catch { XCTAssertTrue(error.localizedDescription.contains("recording")) }
        XCTAssertEqual(commands, 1)
    }

    func testDeleteProtectsOpenRecordingsAndMismatchedPaths() async throws {
        let session = stub { request in
            XCTAssertTrue(request.url?.query?.contains("getinfo") == true, "No delete should be sent")
            return #"{"status":"00000","data":[{"index":"sdcard_0","status":2,"enable":2,"curr_file_name":"current.mp4"}]}"#
        }
        for (name, path) in [("current.mp4", "files/sdcard/current.mp4"),
                             ("other.mp4", "files/sdcard/current.mp4")] {
            let clip = SDClip(filename: name, file_url: path, start_time: nil, duration: 9, file_size: 12)
            do {
                try await CameraAPI(host: "camera.test", session: session).deleteClip(clip)
                XCTFail("A protected file was accepted for deletion")
            } catch {
                XCTAssertTrue(error is LocalizedError)
            }
        }
    }

    func testLastTakeSkipsOpenFileAndFindsCompletedClipOnNextPage() async throws {
        var pages = 0
        let session = stub { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.path, "/record")
            XCTAssertTrue(url.query?.contains("getinfo") == true)
            if pages == 0 {
                pages += 1
                return #"{"status":"00000","data":[{"index":"sdcard_0","status":1,"enable":1,"curr_file_name":"current.mp4"}]}"#
            }
            let page = pages
            pages += 1
            let name = page == 1 ? "current.mp4" : "last.mp4"
            return #"{"status":"00000","data":{"control":{"currentPage":\#(page),"lastPage":2,"sum":2},"storage_files":[{"filename":"\#(name)","file_url":"files/sdcard/\#(name)"}]}}"#
        }
        let last = try await CameraAPI(host: "camera.test", session: session).lastTake()
        XCTAssertEqual(last?.filename, "last.mp4")
        XCTAssertEqual(pages, 3)
    }

    func testUnmountedCardWithIdleTaskCannotRecord() async throws {
        let session = stub { _ in
            #"{"status":"00000","data":[{"index":"sdcard_0","status":0,"enable":0,"storageInfo":{"status":0,"freespace":0}}]}"#
        }
        let result = try await CameraAPI(host: "camera.test", session: session).readCard()
        let card = try XCTUnwrap(result)
        XCTAssertFalse(card.isReady)
        XCTAssertEqual(card.statusText, "No mounted SD card")
    }

    func testLostStatusReplyRetainsStopAndClockUntilCameraConfirmsIdle() async throws {
        var reads = 0
        let session = stub { request in
            XCTAssertTrue(request.url?.query?.contains("getinfo") == true)
            reads += 1
            if reads == 1 {
                return #"{"status":"00000","data":[{"index":"sdcard_0","status":1,"enable":1,"duration":9}]}"#
            }
            if reads == 2 { throw URLError(.timedOut) }
            return #"{"status":"00000","data":[{"index":"sdcard_0","status":2,"enable":0}]}"#
        }
        let recorder = Recorder(session: session)
        let polling = Task { await recorder.monitor("camera.test") }
        defer { polling.cancel() }
        for _ in 0..<250 where recorder.connection != .unreachable {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(recorder.connection, .unreachable)
        XCTAssertTrue(recorder.card?.canStop == true)
        XCTAssertNotNil(recorder.clock)
        XCTAssertFalse(recorder.canControl)
        for _ in 0..<250 where recorder.card?.isReady != true {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(recorder.canControl)
        XCTAssertEqual(recorder.card?.statusText, "Ready")
        XCTAssertNil(recorder.clock)
    }

    func testRateLimitedStopChecksRecorderBeforeRetrying() async throws {
        for stopsOnFirstRequest in [true, false] {
            var recording = true
            var stops = 0
            var readSinceRejection = false
            let session = stub { request in
                if request.url?.query?.contains("setinfo") == true {
                    stops += 1
                    if stops == 1 {
                        recording = !stopsOnFirstRequest
                        return #"{"status":"00009","rsp":"error"}"#
                    }
                    XCTAssertTrue(readSinceRejection)
                    recording = false
                    return #"{"status":"00000","rsp":"succeed"}"#
                }
                if stops > 0 { readSinceRejection = true }
                let n = recording ? 1 : 0
                return #"{"status":"00000","data":[{"index":"sdcard_0","status":\#(n),"enable":\#(n)}]}"#
            }
            let recorder = Recorder(session: session)
            let polling = Task { await recorder.monitor("camera.test") }
            for _ in 0..<100 where !recorder.canControl {
                try await Task.sleep(for: .milliseconds(10))
            }
            await recorder.setRecording(false, on: "camera.test")
            polling.cancel()
            await polling.value
            XCTAssertEqual(stops, stopsOnFirstRequest ? 1 : 2)
            XCTAssertTrue(recorder.card?.isReady == true)
            XCTAssertNil(recorder.notice)
        }
    }

    func testRecordingStateComesFromCameraAfterLostAcknowledgement() async throws {
        var active = false
        var commands = [Int]()
        let session = stub { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/record")
            if request.url?.query?.contains("setinfo") == true {
                let input = try XCTUnwrap(request.httpBodyStream)
                input.open()
                defer { input.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                let size = input.read(&buffer, maxLength: buffer.count)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(buffer.prefix(size))) as? [String: Any])
                XCTAssertEqual(json["opt"] as? String, "set_task_enable")
                let data = try XCTUnwrap(json["data"] as? [String: Any])
                XCTAssertEqual(data["index"] as? String, "sdcard_0")
                let enable = try XCTUnwrap(data["enable"] as? Int)
                commands.append(enable)
                active = enable == 1
                throw URLError(.networkConnectionLost)
            }
            let n = active ? 1 : 0
            return #"{"status":"00000","data":[{"index":"sdcard_0","status":\#(n),"enable":\#(n)}]}"#
        }
        let recorder = Recorder(session: session)
        let polling = Task { await recorder.monitor("camera.test") }
        defer { polling.cancel() }
        for _ in 0..<100 where !recorder.canControl {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(recorder.card?.isReady == true)
        await recorder.setRecording(true, on: "camera.test")
        XCTAssertTrue(recorder.card?.isActive == true)
        XCTAssertNil(recorder.notice)
        await recorder.setRecording(true, on: "camera.test")
        await recorder.setRecording(false, on: "camera.test")
        XCTAssertTrue(recorder.card?.isReady == true)
        XCTAssertEqual(commands, [1, 0])
    }

    nonisolated private static func speedCard(_ state: Int, write: Double, read: Double, enable: Int = 0) -> String {
        #"{"status":"00000","data":[{"index":"sdcard_0","status":0,"enable":\#(enable),"storageInfo":{"index":1,"status":1,"#
            + #""freespace":122025,"speed_test_status":\#(state),"write_speed":\#(write),"read_speed":\#(read)}}]}"#
    }

    func testDecodesCapturedCardSpeedAndOlderRepliesWithoutIt() throws {
        // Captured from a POVZoom after a completed speed test.
        let captured = #"{"rsp":"succeed","status":"00000","data":[{"index":"sdcard_0","name":"SD CARD","enable":0,"storage_id":0,"status":0,"curr_file_name":"","duration":0,"storageInfo":{"name":"TF","index":0,"mount_path":"/mnt/sdcard","status":1,"totalspace":122038,"freespace":122025,"usagespace":13,"file_system":2,"record_path":"/DCIM/POVZoom","speed_test_status":2,"write_speed":63.47551955506199,"read_speed":265.4103908168005}}]}"#
        struct Reply: Decodable { let data: [SDRecording] }
        let card = try XCTUnwrap(JSONDecoder().decode(Reply.self, from: Data(captured.utf8)).data.first)
        XCTAssertTrue(card.isReady)
        XCTAssertEqual(card.storageInfo?.index, 0)
        XCTAssertEqual(card.storageInfo?.speed, .measured(write: 63.47551955506199, read: 265.4103908168005))
        XCTAssertEqual(card.storageInfo?.fileSystemName, "exFAT")
        XCTAssertEqual(card.storageInfo?.sizeText, "119.2 GiB")
        let older = try JSONDecoder().decode(SDRecording.Storage.self, from: Data(#"{"status":1,"freespace":12000}"#.utf8))
        XCTAssertEqual(older.speed, .untested)
        XCTAssertNil(older.fileSystemName)
        XCTAssertNil(older.sizeText)
        XCTAssertEqual(SDRecording.Storage(status: 1, freespace: 0, speed_test_status: 1).speed, .testing)
        XCTAssertEqual(SDRecording.Storage(status: 1, freespace: 0, speed_test_status: 3).speed, .failed)
    }

    func testCardFileSystemNamesMatchCameraCodes() {
        let names = [0, 1, 2, 3, 8, 9].map { SDRecording.Storage(status: 1, freespace: 0, file_system: $0).fileSystemName }
        XCTAssertEqual(names, [nil, "FAT32", "exFAT", "NTFS", "ext4", "Type 9"])
    }

    func testCardSpeedRatingMatchesCameraThresholds() {
        XCTAssertEqual(CardSpeed.rating(write: 9.99), .tooSlow)
        XCTAssertEqual(CardSpeed.rating(write: 10), .usable)
        XCTAssertEqual(CardSpeed.rating(write: 20), .usable)
        XCTAssertEqual(CardSpeed.rating(write: 20.01), .recommended)
    }

    func testCardSpeedTestStartsOnListedCardAndIgnoresPreviousResult() async throws {
        // The camera keeps the previous numbers while testing, as captured from a POVZoom.
        // A test that finishes between polls is recognized by its changed numbers.
        for sawTest in [true, false] {
            var started = 0
            var pollsAfterStart = 0
            let session = stub { request in
                if request.url?.path == "/storage" {
                    XCTAssertEqual(request.url?.query?.contains("setinfo"), true)
                    let body = try Self.body(request)
                    XCTAssertEqual(body["group"] as? String, "test_storage_speed")
                    XCTAssertEqual((body["data"] as? CameraFields)?["storage_id"] as? Int, 1)
                    started += 1
                    return #"{"rsp":"succeed","status":"00000"}"#
                }
                guard started > 0 else { return Self.speedCard(2, write: 63.5, read: 265.4) }
                pollsAfterStart += 1
                if sawTest && pollsAfterStart < 3 { return Self.speedCard(1, write: 63.5, read: 265.4) }
                return Self.speedCard(2, write: 71.4, read: 260.4)
            }
            let result = try await CameraAPI(host: "camera.test", session: session).testCardSpeed(poll: .milliseconds(1))
            XCTAssertEqual(result, .measured(write: 71.4, read: 260.4))
            XCTAssertEqual(started, 1)
            XCTAssertEqual(pollsAfterStart, sawTest ? 3 : 1)
        }
    }

    func testCardSpeedTestWaitsForANewResultAndReportsFailure() async throws {
        // An unchanged previous result never counts as the new one.
        var session = stub { request in
            request.url?.path == "/storage" ? #"{"rsp":"succeed","status":"00000"}"# : Self.speedCard(2, write: 63.5, read: 265.4)
        }
        do {
            _ = try await CameraAPI(host: "camera.test", session: session)
                .testCardSpeed(poll: .milliseconds(1), timeout: .milliseconds(30))
            XCTFail("An unchanged result was accepted")
        } catch let error as CardSpeedTestError { XCTAssertEqual(error, .noResult) }

        var polls = 0
        session = stub { request in
            if request.url?.path == "/storage" { return #"{"rsp":"succeed","status":"00000"}"# }
            polls += 1
            return Self.speedCard(polls < 3 ? (polls == 1 ? 0 : 1) : 3, write: 0, read: 0)
        }
        do {
            _ = try await CameraAPI(host: "camera.test", session: session).testCardSpeed(poll: .milliseconds(1))
            XCTFail("A failed test was reported as a result")
        } catch let error as CardSpeedTestError { XCTAssertEqual(error, .failed) }
    }

    func testDownloadsAFinishedClipNamedAfterItAndRefusesAnOpenOne() async throws {
        var clip = SDClip(filename: "take.mp4", file_url: "files/sdcard/DCIM/POVZoom/take.mp4",
                          start_time: nil, duration: 3, file_size: 1)
        let session = stub { request in
            XCTAssertEqual(request.url?.port, 8080)
            XCTAssertEqual(request.url?.path, "/files/sdcard/DCIM/POVZoom/take.mp4")
            return "clip bytes"
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let api = CameraAPI(host: "camera.test", session: session)
        let file = try await api.download(clip, to: folder)
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
        XCTAssertEqual(file.lastPathComponent, "take.mp4")
        XCTAssertEqual(try String(contentsOf: file), "clip bytes")

        clip.end_time = "0000-00-00 00:00:00"
        do {
            _ = try await api.download(clip, to: folder)
            XCTFail("A clip still being written was downloaded")
        } catch is ClipDownloadError {}
    }

    func testCardSpeedTestNeverStartsWhileRecording() async throws {
        var started = false
        let session = stub { request in
            if request.url?.path == "/storage" { started = true }
            return Self.speedCard(0, write: 0, read: 0, enable: 1)
        }
        do {
            _ = try await CameraAPI(host: "camera.test", session: session).testCardSpeed(poll: .milliseconds(1))
            XCTFail("The test started during a recording")
        } catch let error as CardSpeedTestError { XCTAssertEqual(error, .unavailable) }
        XCTAssertFalse(started)
    }
}
