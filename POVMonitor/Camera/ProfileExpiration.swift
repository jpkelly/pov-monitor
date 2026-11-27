import Foundation

enum ProfileExpiration {
    static func read(_ profile: Data) -> Date? {
        // A development profile embeds its XML property list inside a binary CMS envelope.
        guard let start = profile.range(of: Data("<plist".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let values = try? PropertyListSerialization.propertyList(from: profile[start.lowerBound..<end.upperBound],
                                                                       format: nil) as? [String: Any] else { return nil }
        return values["ExpirationDate"] as? Date
    }

    static func days(until end: Date, now: Date) -> Int {
        max(0, Int(ceil(end.timeIntervalSince(now) / 86400)))
    }
}
