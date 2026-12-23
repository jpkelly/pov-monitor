import SwiftUI

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    private static let appIcon = Bundle.main.url(forResource: "AppIcon60@3x", withExtension: "png")
        .flatMap { UIImage(contentsOfFile: $0.path) }
    private var expiration: Date? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let bytes = try? Data(contentsOf: url) else { return nil }
        return ProfileExpiration.read(bytes)
    }
    /// The release day from the build settings, shown as that calendar day in every time zone.
    private static let published: String? = {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "POVPublishDate") as? String,
              let day = try? Date(raw, strategy: .iso8601.year().month().day()) else { return nil }
        return day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
    }()
    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        Group {
                            if let icon = Self.appIcon {
                                Image(uiImage: icon).renderingMode(.original).resizable()
                            } else {
                                ZStack {
                                    Color(white: 0.08)
                                    Image(systemName: "viewfinder").font(.largeTitle).foregroundStyle(.white)
                                    Circle().fill(.red).frame(width: 14, height: 14)
                                }
                            }
                        }
                        .frame(width: 60, height: 60).clipShape(RoundedRectangle(cornerRadius: 13))
                        .accessibilityHidden(true)
                        VStack(alignment: .leading) {
                            Text("POV Monitor").font(.headline)
                            let info = Bundle.main.infoDictionary
                            Text("Version \(info?["CFBundleShortVersionString"] as? String ?? "–") (\(info?["CFBundleVersion"] as? String ?? "–"))")
                                .font(.subheadline).foregroundStyle(.secondary)
                            if let published = Self.published {
                                Text("Published \(published)").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Signing") {
                    if let end = expiration {
                        TimelineView(.periodic(from: .now, by: 60)) { time in
                            let days = ProfileExpiration.days(until: end, now: time.date)
                            LabeledContent("Days remaining", value: days == 0 ? "Expired" : "\(days)")
                        }
                        LabeledContent("Expires", value: end.formatted(date: .abbreviated, time: .shortened))
                    } else { Text("Signing expiration unavailable for this installation.") }
                    Text("Refresh POV Monitor in AltStore to renew its signing period.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle("About")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
