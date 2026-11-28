import Foundation

/// Some POVZoom recordings declare an `mdat` box that ends before the media data does, so
/// players stop at the bytes after it and never reach the `moov` index at the end of the file.
/// This corrects the declared size in a downloaded copy, and only when a complete `moov` box
/// ends exactly at the end of the file.
enum ClipRepair {
    enum Outcome: Equatable { case intact, repaired, unrepairable }

    private struct Box { let offset: UInt64; let headerSize: UInt64; let size: UInt64; let type: String }
    private static let moovSearchLimit: UInt64 = 64 << 20

    static func repair(fileAt url: URL) throws -> Outcome {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()

        var offset: UInt64 = 0
        var media: Box?
        var indexed = false
        while offset < length {
            guard let box = try readBox(file, at: offset, length: length) else { break }
            if box.type == "mdat" { media = box }
            if box.type == "moov" { indexed = true }
            offset += box.size
        }
        if offset == length && indexed { return .intact }
        guard let media else { return .unrepairable }
        let searchFrom: UInt64
        if offset < length && offset == media.offset + media.size {
            searchFrom = offset  // The declared mdat ends too early.
        } else if offset == length && media.offset + media.size == length {
            searchFrom = media.offset + media.headerSize  // The mdat claims the rest of the file.
        } else {
            return .unrepairable
        }
        guard let moov = try findIndex(file, after: searchFrom, length: length) else { return .unrepairable }
        let corrected = moov - media.offset
        if media.headerSize == 16 {
            try file.seek(toOffset: media.offset + 8)
            try file.write(contentsOf: bigEndian(corrected, bytes: 8))
        } else {
            guard corrected <= UInt64(UInt32.max) else { return .unrepairable }
            try file.seek(toOffset: media.offset)
            try file.write(contentsOf: bigEndian(corrected, bytes: 4))
        }
        return .repaired
    }

    /// A top-level box whose size is plausible and whose type is four printable characters.
    private static func readBox(_ file: FileHandle, at offset: UInt64, length: UInt64) throws -> Box? {
        guard length - offset >= 8 else { return nil }
        try file.seek(toOffset: offset)
        let header = try file.read(upToCount: 16) ?? Data()
        guard header.count >= 8 else { return nil }
        let typeBytes = header[header.startIndex + 4 ..< header.startIndex + 8]
        guard typeBytes.allSatisfy({ (0x20...0x7e).contains($0) }),
              let type = String(bytes: typeBytes, encoding: .ascii) else { return nil }
        var size = number(header, at: 0, bytes: 4)
        var headerSize: UInt64 = 8
        if size == 1 {
            guard header.count >= 16 else { return nil }
            size = number(header, at: 8, bytes: 8)
            headerSize = 16
        } else if size == 0 {
            size = length - offset
        }
        guard size >= headerSize, size <= length - offset else { return nil }
        return Box(offset: offset, headerSize: headerSize, size: size, type: type)
    }

    /// The start of a `moov` box that begins with `mvhd` and ends exactly at the end of the file.
    private static func findIndex(_ file: FileHandle, after start: UInt64, length: UInt64) throws -> UInt64? {
        let floor = max(start, length > moovSearchLimit ? length - moovSearchLimit : 0)
        guard length - floor >= 16 else { return nil }
        let chunk: UInt64 = 1 << 20
        var end = length
        while end > floor {
            // Overlap chunks so a box header split across a boundary is still found.
            let begin = max(floor, end > chunk ? end - chunk : 0)
            try file.seek(toOffset: begin)
            let data = try file.read(upToCount: Int(min(end + 15, length) - begin)) ?? Data()
            let found: UInt64? = data.withUnsafeBytes { raw in
                let b = raw.bindMemory(to: UInt8.self)
                var index = b.count - 16
                while index >= 0 {
                    // "moov" followed by its first child, "mvhd".
                    if b[index + 4] == 0x6d, b[index + 5] == 0x6f, b[index + 6] == 0x6f, b[index + 7] == 0x76,
                       b[index + 12] == 0x6d, b[index + 13] == 0x76, b[index + 14] == 0x68, b[index + 15] == 0x64 {
                        let size = (0..<4).reduce(UInt64(0)) { $0 << 8 | UInt64(b[index + $1]) }
                        if begin + UInt64(index) + size == length { return begin + UInt64(index) }
                    }
                    index -= 1
                }
                return nil
            }
            if let found { return found }
            end = begin
        }
        return nil
    }

    private static func number(_ data: Data, at index: Int, bytes: Int) -> UInt64 {
        data[data.startIndex + index ..< data.startIndex + index + bytes].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func bigEndian(_ value: UInt64, bytes: Int) -> Data {
        Data((0..<bytes).reversed().map { UInt8(truncatingIfNeeded: value >> (UInt64($0) * 8)) })
    }
}
