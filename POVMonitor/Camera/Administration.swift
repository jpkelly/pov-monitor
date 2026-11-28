import Foundation
import Darwin

struct CameraSettingError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct LocalFeeds: Decodable {
    struct RTSP: Decodable, Identifiable {
        let name: String, url: String
        let stream_id: Int, width: Int?, height: Int?, framerate: Int?
        let enabled: Int
        var id: Int { stream_id }
        enum CodingKeys: String, CodingKey { case name, url, stream_id, width, height, framerate, enabled = "switch" }
    }
    struct SRT: Decodable {
        let port: Int, streamId: String, url: String, passphrase: String?, key_length: Int?
        let enabled: Int
        enum CodingKeys: String, CodingKey { case port, streamId, url, passphrase, key_length, enabled = "switch" }
    }
    let rtsp: [RTSP], srt: [SRT]

    static func address(_ raw: String, on host: String) -> URL? {
        guard var parts = URLComponents(string: raw), parts.host != nil,
              ["rtsp", "srt"].contains(parts.scheme?.lowercased() ?? "") else { return nil }
        parts.host = host
        return parts.url
    }
}

enum NDIFormat: Int, CaseIterable {
    case hx1 = 1, hx2, hx3, live
    var label: String { self == .live ? "Live" : "HX\(rawValue)" }
    static func usesHX(_ mode: Int?) -> Bool { (1...3).contains(mode ?? 0) }
}

struct NDISender: Decodable, Equatable {
    struct Multicast: Decodable, Equatable {
        var enable: Int, netprefix: String, netmask: String, ttl: Int
    }
    let activate: Int, enabled: Int
    var mode_id: Int, machinename: String, groups: String
    var multicast: Multicast?
    var discovery_enable: Int?, discovery: String?
    var formatLabel: String { NDIFormat(rawValue: mode_id)?.label ?? "Mode \(mode_id)" }
    var activeMode: Int? { enabled == 1 ? mode_id : nil }
    var activeHX: Int? { NDIFormat.usesHX(activeMode) ? activeMode : nil }
    enum CodingKeys: String, CodingKey { case activate, mode_id, machinename, groups, multicast, discovery_enable, discovery, enabled = "switch" }

    fileprivate func edits(from original: Self) throws -> [NDIEdit] {
        let name = machinename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name == original.machinename || (1...34).contains(name.utf16.count) else {
            throw CameraSettingError("Use 1–34 characters for the source name.")
        }
        guard mode_id == original.mode_id || NDIFormat(rawValue: mode_id) != nil else {
            throw CameraSettingError("Select a format supported by this camera.")
        }
        var result: [NDIEdit] = []
        func add(_ key: String, _ old: AnyHashable?, _ value: AnyHashable?, multicast: Bool = false) {
            if let old, let value, old != value {
                result.append(NDIEdit(key: key, multicast: multicast, before: old, after: value))
            }
        }
        func list(_ raw: String) -> [String] {
            raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        add("machinename", original.machinename, name)
        if groups != original.groups {
            let groups = list(groups).joined(separator: ",")
            add("groups", original.groups, groups.isEmpty ? "Public" : groups)
        }
        add("mode_id", original.mode_id, mode_id)
        if let m = multicast, let old = original.multicast, m != old {
            if (m.enable == 1 || m.netprefix != old.netprefix),
               !(CameraLAN.ipv4(m.netprefix) && (224...239).contains(Int(m.netprefix.split(separator: ".").first ?? "") ?? 0)) {
                throw CameraSettingError("Enter a multicast IPv4 address from 224.0.0.0 to 239.255.255.255.")
            }
            if (m.enable == 1 || m.netmask != old.netmask), !CameraLAN.validMask(m.netmask) {
                throw CameraSettingError("Enter a contiguous IPv4 subnet mask.")
            }
            if (m.enable == 1 || m.ttl != old.ttl), !(1...5).contains(m.ttl) {
                throw CameraSettingError("Use a multicast TTL from 1 to 5.")
            }
            add("enable", old.enable, m.enable, multicast: true)
            add("netprefix", old.netprefix, m.netprefix, multicast: true)
            add("netmask", old.netmask, m.netmask, multicast: true)
            add("ttl", old.ttl, m.ttl, multicast: true)
        }
        if discovery_enable != original.discovery_enable || discovery != original.discovery {
            let servers = list(discovery ?? "")
            if (discovery_enable == 1 && servers.isEmpty) || !servers.allSatisfy(CameraLAN.ipv4) {
                throw CameraSettingError("Enter a discovery server IPv4 address. Separate multiple addresses with commas.")
            }
            add("discovery_enable", original.discovery_enable, discovery_enable)
            if discovery != original.discovery { add("discovery", original.discovery, servers.joined(separator: ",")) }
        }
        return result
    }
}

private struct NDIEdit {
    let key: String, multicast: Bool
    let before: AnyHashable, after: AnyHashable

    func value(in data: CameraFields) -> AnyHashable? {
        let fields = multicast ? data["multicast"] as? CameraFields : data
        return fields?[key] as? AnyHashable
    }
    func apply(to data: inout CameraFields) throws {
        let current = value(in: data)
        guard current != after else { return }
        guard current == before else {
            throw CameraSettingError("This setting changed on the camera. Reopen Sender settings before saving.")
        }
        if multicast {
            guard var fields = data["multicast"] as? CameraFields else { throw CameraAPI.Failure.unexpectedResponse }
            fields[key] = after.base
            data["multicast"] = fields
        } else {
            data[key] = after.base
        }
    }
}

struct StreamDestination: Decodable, Identifiable {
    let index: Int, name: String, kind: String, status: Int?, url: String?, enabled: Int
    var id: Int { index }
    enum CodingKeys: String, CodingKey { case index, name, status, url, kind = "protocol", enabled = "switch" }
}

struct CameraLAN: Decodable, Equatable {
    var ip: String, subnetmask: String, gateway: String, dns1: String, dns2: String
    var ip_dhcp_switch: Int
    static func ipv4(_ s: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, s, &address) == 1
    }
    static func validMask(_ value: String) -> Bool {
        var mask = in_addr()
        guard inet_pton(AF_INET, value, &mask) == 1 else { return false }
        let inverse = ~UInt32(bigEndian: mask.s_addr)
        return mask.s_addr != 0 && (inverse & (inverse &+ 1)) == 0
    }
    var valid: Bool {
        if ip_dhcp_switch == 1 { return true }
        return Self.ipv4(ip) && Self.ipv4(gateway) && Self.validMask(subnetmask)
            && [dns1, dns2].allSatisfy { $0.isEmpty || Self.ipv4($0) }
    }
}

struct CameraIdentity: Decodable {
    let device_name: String?, model: String?, firmware_version: String?, hardware_version: String?
}

/// LED colors the app sets in the camera's Manual tally mode.
enum TallyColor: String, Equatable {
    case off, red, green
}

/// The camera's front tally LED. Modes and colors are indexes into the camera's own lists.
struct TallyLight: Equatable {
    var enabled: Bool
    var mode: Int
    var color: Int
    let modes: [String]
    let colors: [String]

    init(fields: CameraFields) throws {
        guard let enabled = fields["switch"] as? Int, let mode = fields["mode_id"] as? Int,
              let color = fields["color_id"] as? Int, let modes = fields["mode_list"] as? [String],
              let colors = fields["color_list"] as? [String] else { throw CameraAPI.Failure.unexpectedResponse }
        self.enabled = enabled == 1
        self.mode = mode
        self.color = color
        self.modes = modes
        self.colors = colors
    }

    // POVZoom firmware 2.0 also lists a recorder mode, but it leaves the LED dark during SD
    // recording. The app drives Manual mode instead.
    var manualMode: Int? { modes.firstIndex { $0.lowercased() == "manual" } }
    private func color(_ name: String) -> Int? { colors.firstIndex { $0.lowercased() == name } }

    /// True when the app can set this color in Manual mode, and switch the LED off again.
    func supports(_ tally: TallyColor) -> Bool { target(tally) != nil && target(.off) != nil }

    /// Whether the LED is switched on in Manual mode with this color.
    func shows(_ tally: TallyColor) -> Bool {
        guard let target = target(tally) else { return false }
        return enabled && mode == target.mode && color == target.color
    }

    fileprivate func target(_ tally: TallyColor) -> (mode: Int, color: Int)? {
        guard let manualMode, let color = color(tally.rawValue) else { return nil }
        return (manualMode, color)
    }
}

extension CameraAPI {
    private func readFields(_ path: String, _ group: String, _ opt: String? = nil) async throws -> CameraFields {
        var body: CameraFields = ["group": group]
        body["opt"] = opt
        let reply = try await json(path: path, body: body)
        guard let data = reply["data"] as? CameraFields else { throw Failure.unexpectedResponse }
        return data
    }

    private func decoded<T: Decodable>(_ data: Any) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: data))
    }

    func localFeeds() async throws -> LocalFeeds {
        try await decoded(readFields("/stream", "get_local_server"))
    }
    func ndiSender() async throws -> NDISender {
        try await decoded(readFields("/video", "ndi", "get_ndi_info"))
    }
    func networkLAN() async throws -> CameraLAN {
        try await decoded(readFields("/network", "lan", "get_lan_info"))
    }
    func identity() async throws -> CameraIdentity {
        try await decoded(readFields("/system", "sys_attr", "get_sys_attr_info"))
    }
    func tallyLight() async throws -> TallyLight {
        try await TallyLight(fields: readFields("/system", "tally_led", "get_tally_led_info"))
    }

    /// Sets the LED color in Manual mode, then verifies the camera's readback.
    /// Like the camera's web interface, this switches the LED on separately and rewrites the
    /// full tally record, so only the mode and color change.
    @discardableResult
    func setTally(_ tally: TallyColor) async throws -> TallyLight {
        var data = try await readFields("/system", "tally_led", "get_tally_led_info")
        let current = try TallyLight(fields: data)
        guard let target = current.target(tally) else {
            throw CameraSettingError("This camera's tally light has no manual \(tally.rawValue) setting.")
        }
        if current.shows(tally) { return current }
        if !current.enabled {
            _ = try await json(path: "/system", setting: true, body: ["group": "tally_led", "opt": "set_tally_led_switch",
                "data": ["switch": 1]])
        }
        if current.mode != target.mode || current.color != target.color {
            data["switch"] = 1
            data["mode_id"] = target.mode
            data["color_id"] = target.color
            _ = try await json(path: "/system", setting: true, body: ["group": "tally_led", "opt": "set_tally_led_info",
                "data": data])
        }
        let applied = try await tallyLight()
        guard applied.shows(tally) else { throw CameraSettingError("The camera didn't apply the tally light change.") }
        return applied
    }

    func destinations() async throws -> [StreamDestination] {
        let reply = try await json(path: "/stream", body: ["group": "getStreamStatus"])
        guard let list = reply["publish_status"] as? [CameraFields] else { throw Failure.unexpectedResponse }
        return try decoded(list)
    }

    func switchNDI(_ enabled: Bool) async throws {
        let sender = try await ndiSender()
        guard sender.activate == 1 else { throw CameraSettingError("NDI activation is required on this camera.") }
        if enabled, (1...3).contains(sender.mode_id), try await destinations().contains(where: { $0.enabled == 1 }) {
            throw CameraSettingError("Stop the outgoing WAN stream before enabling NDI.")
        }
        _ = try await json(path: "/video", setting: true, body: ["group": "ndi", "opt": "ndi_switch",
            "data": ["switch": enabled ? 1 : 0]])
    }

    func encoderNDIMode() async throws -> Int? {
        do { return try await ndiSender().activeMode }
        catch Failure.camera("00004") { return nil }
    }

    func saveNDI(original: NDISender, draft: NDISender) async throws {
        let edits = try draft.edits(from: original)
        guard !edits.isEmpty else { return }
        var data = try await readFields("/video", "ndi", "get_ndi_info")
        let current: NDISender = try decoded(data)
        guard current.activate == 1 else { throw CameraSettingError("NDI activation is required on this camera.") }
        guard !edits.allSatisfy({ $0.value(in: data) == $0.after }) else { return }
        for edit in edits { try edit.apply(to: &data) }
        // Validate the merged values too, in case another controller edited a related field.
        let merged: NDISender = try decoded(data)
        _ = try merged.edits(from: current)
        if merged.mode_id != current.mode_id, merged.activeHX != nil,
           try await destinations().contains(where: { $0.enabled == 1 }) {
            throw CameraSettingError("Stop the outgoing WAN stream before switching NDI to HX.")
        }
        var acknowledgementError: Error?
        do { _ = try await json(path: "/video", setting: true, body: ["group": "ndi", "opt": "set_ndi_info", "data": data]) }
        catch { acknowledgementError = error }
        for attempt in 0..<4 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .milliseconds(450)) }
            if let actual = try? await readFields("/video", "ndi", "get_ndi_info"),
               edits.allSatisfy({ $0.value(in: actual) == $0.after }) { return }
        }
        throw acknowledgementError ?? CameraSettingError("The camera has not confirmed the new NDI sender settings.")
    }

    func switchSRT(_ enabled: Bool) async throws {
        _ = try await json(path: "/stream", setting: true, body: ["group": "set_srt_local_switch",
            "data": ["switch": enabled ? 1 : 0]])
    }

    func saveSRT(port: Int, streamID: String, passphrase: String, keyLength: Int) async throws {
        guard ((1025...65530).contains(port) || port == 778), !streamID.isEmpty,
              !streamID.contains(where: \.isWhitespace), [16, 24, 32].contains(keyLength),
              passphrase.isEmpty || ((10...79).contains(passphrase.utf8.count) && !passphrase.contains(where: \.isWhitespace))
        else { throw CameraSettingError("Check the port, stream ID, and passphrase. Use 10–79 characters for encryption or leave the passphrase empty.") }
        let server = try await readFields("/stream", "get_local_server")
        guard var row = (server["srt"] as? [CameraFields])?.first else { throw Failure.unexpectedResponse }
        guard row["switch"] as? Int == 0 else { throw CameraSettingError("Turn off SRT Listener to edit its settings.") }
        row["port"] = port
        row["streamId"] = streamID
        row["passphrase"] = passphrase
        row["key_length"] = keyLength
        _ = try await json(path: "/stream", setting: true, body: ["group": "set_srt_local_info", "data": row])
    }

    func switchDestination(_ target: StreamDestination, enabled: Bool) async throws {
        guard let current = try await destinations().first(where: { $0.id == target.id }),
              current.name == target.name, current.url == target.url, current.kind == target.kind else {
            throw CameraSettingError("This destination changed. Refresh the list and select it again.")
        }
        if enabled, try await ndiSender().activeHX != nil {
            throw CameraSettingError("Turn off NDI Sender before starting a WAN stream.")
        }
        _ = try await json(path: "/stream", setting: true, body: ["group": "publish", "opt": "update_publish_switch",
            "data": ["index": target.index, "switch": enabled ? 1 : 0]])
    }

    func addDestination(name: String, url: String, key: String) async throws {
        guard !name.isEmpty, let address = URLComponents(string: url), address.host?.isEmpty == false,
              let scheme = address.scheme?.lowercased(), ["rtmp", "rtmps", "srt"].contains(scheme)
        else { throw CameraSettingError("Enter a name and a complete RTMP, RTMPS, or SRT URL.") }
        let data: CameraFields = ["service": "custom", "name": name, "desc": name, "protocol": scheme == "srt" ? "SRT" : "RTMP",
                                  "url": url, "key": scheme == "srt" ? "" : key, "switch": 0, "stream_id": 0]
        _ = try await json(path: "/stream", setting: true, body: ["group": "publish", "opt": "add_publish_info", "data": data])
    }

    private func sendRestartingCommand(path: String, body: CameraFields) async throws {
        if let card = try await readCard(), card.enable != 0 || card.isActive {
            throw CameraSettingError("Stop the SD recording before restarting the camera or changing its LAN address.")
        }
        let bytes = try await requestData(path: path, setting: true, body: JSONSerialization.data(withJSONObject: body))
        guard let reply = try JSONSerialization.jsonObject(with: bytes) as? CameraFields,
              let status = reply["status"] as? String else { throw Failure.unexpectedResponse }
        if status == "00010", reply["rsp"] as? String != "error" { return }
        try check(status, reply["rsp"] as? String)
    }

    func restartCamera() async throws {
        try await sendRestartingCommand(path: "/system", body: ["group": "syscontrol", "opt": "set_reboot_info",
            "data": ["command": "reboot"]])
    }

    func applyLAN(_ edited: CameraLAN, original: CameraLAN) async throws {
        guard edited.valid else { throw CameraSettingError("Check the IPv4 address, subnet mask, gateway, and DNS entries.") }
        var data = try await readFields("/network", "lan", "get_lan_info")
        let current: CameraLAN = try decoded(data)
        guard current == original else { throw CameraSettingError("The LAN settings changed. Reopen Network to load the current values.") }
        data["ip_dhcp_switch"] = edited.ip_dhcp_switch
        if edited.ip_dhcp_switch == 0 {
            data["ip"] = edited.ip
            data["subnetmask"] = edited.subnetmask
            data["gateway"] = edited.gateway
            data["dns1"] = edited.dns1
            data["dns2"] = edited.dns2
        }
        try await sendRestartingCommand(path: "/network", body: ["group": "lan", "opt": "set_lan_info", "data": data])
    }

    static func minutesRemaining(freeMiB: Int, bitsPerSecond: Int) -> Int? {
        guard freeMiB >= 0, bitsPerSecond > 0 else { return nil }
        return Int(Double(freeMiB) * 1_048_576 * 8 / Double(bitsPerSecond) / 60)
    }

    static func timeLeftText(minutes: Int) -> String {
        guard minutes >= 60 else { return "~\(max(0, minutes)) min" }
        return minutes % 60 == 0 ? "~\(minutes / 60) h" : "~\(minutes / 60) h \(minutes % 60) min"
    }
}
