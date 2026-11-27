import SwiftUI
@preconcurrency import WebKit

struct CameraNetworkSettingsView: View {
    let host: String
    @AppStorage("homeAddress") private var homeAddress = "10.0.0.169"
    @State private var original: CameraLAN?
    @State private var draft: CameraLAN?
    @State private var busy = false
    @State private var message: String?
    @State private var confirm = false

    var body: some View {
        Form {
            if let data = draft {
                Section("Camera Ethernet") {
                    Toggle("Automatic address (DHCP)", isOn: Binding(get: { data.ip_dhcp_switch == 1 }, set: { draft?.ip_dhcp_switch = $0 ? 1 : 0 }))
                    Group {
                        field("IP address", \.ip)
                        field("Subnet mask", \.subnetmask)
                        field("Gateway", \.gateway)
                        field("Primary DNS", \.dns1)
                        field("Secondary DNS", \.dns2)
                    }.disabled(data.ip_dhcp_switch == 1)
                    Button("Apply LAN settings…") { confirm = true }.disabled(!data.valid || draft == original)
                }
            }
            if busy { ProgressView() }
            if let message { Text(message).font(.footnote) }
            Section {
                NavigationLink("Wi-Fi, hotspot & advanced ports") {
                    CameraWebPage(host: host, route: "/setting/network").navigationTitle("Camera network")
                }
            } footer: { Text("These settings open the camera’s own network controls inside POV Monitor.") }
        }
        .disabled(busy)
        .navigationTitle("Network").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button { Task { await read() } } label: { Image(systemName: "arrow.clockwise") }
            .disabled(busy).accessibilityLabel("Refresh network settings") }
        .task { await read() }
        .alert("Apply network settings?", isPresented: $confirm) {
            Button("Apply", role: .destructive) { Task { await apply() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The camera may restart and its streams will disconnect. With DHCP, check the new address on your router if the camera moves.") }
    }

    private func field(_ name: String, _ key: WritableKeyPath<CameraLAN, String>) -> some View {
        LabeledContent(name) {
            TextField(name, text: Binding(get: { draft?[keyPath: key] ?? "" }, set: { draft?[keyPath: key] = $0 }))
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
        }
    }

    @MainActor private func read() async {
        busy = true
        defer { busy = false }
        do {
            original = try await CameraAPI(host: host).networkLAN()
            draft = original
            message = nil
        } catch { message = error.localizedDescription }
    }

    @MainActor private func apply() async {
        guard !busy, let original, let draft else { return }
        busy = true
        defer { busy = false }
        do {
            try await CameraAPI(host: host).applyLAN(draft, original: original)
            self.original = draft
            message = "Settings accepted. Reconnecting to the camera…"
            if draft.ip_dhcp_switch == 0 && homeAddress == original.ip { homeAddress = draft.ip }
        } catch {
            message = "Couldn’t confirm the change. \(error.localizedDescription)"
            // After a static address change, the reply can be lost on the old connection.
            if error is URLError, draft.ip_dhcp_switch == 0, draft.ip != original.ip,
               let actual = try? await CameraAPI(host: draft.ip).networkLAN(), actual == draft {
                self.original = actual
                if homeAddress == original.ip { homeAddress = actual.ip }
                message = "Camera reachable at \(actual.ip)."
            }
        }
    }
}

struct CameraWebPage: View {
    let host: String
    let route: String
    @State private var failure: String?
    @State private var attempt = 0
    var body: some View {
        Group {
            if let failure {
                VStack(spacing: 12) {
                    Text(failure).multilineTextAlignment(.center)
                    Button("Try again") { self.failure = nil; attempt += 1 }
                }.padding()
            } else {
                CameraWebConsole(host: host, route: route) { failure = $0 }.id(attempt)
            }
        }.navigationBarTitleDisplayMode(.inline)
    }
}

private struct CameraWebConsole: UIViewRepresentable {
    let host: String
    let route: String
    let failed: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(host: host, failed: failed) }
    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.navigationDelegate = context.coordinator
        var parts = URLComponents()
        parts.scheme = "http"
        parts.host = host
        parts.path = "/"
        parts.fragment = route
        if let url = parts.url { view.load(URLRequest(url: url)) }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
    final class Coordinator: NSObject, WKNavigationDelegate {
        let host: String
        let failed: (String) -> Void
        init(host: String, failed: @escaping (String) -> Void) { self.host = host; self.failed = failed }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            decisionHandler(action.targetFrame?.isMainFrame != true || url?.host == host ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { failed(error.localizedDescription) }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { failed(error.localizedDescription) }
        }
    }
}
