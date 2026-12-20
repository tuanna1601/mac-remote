import SwiftUI
import UniformTypeIdentifiers
import DesktopCore

@main struct MacRemoteApp: App {
    @StateObject private var session = Session()
    var body: some Scene {
        Window("Mac Remote", id: "desktop") {
            MainView(session: session)
                .frame(minWidth: 800, minHeight: 560)
                .onDisappear { session.stop() }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in session.release() }
        }
        .defaultSize(width: 1100, height: 740)
    }
}

struct MainView: View {
    @ObservedObject var session: Session
    var idle: Bool { session.phase == .idle }

    private func saveMeasurements() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Mac Remote measurements.csv"
        let csv = ([Measurement.header] + session.measurements).joined(separator: "\n") + "\n"
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            do { try csv.write(to: url, atomically: true, encoding: .utf8) }
            catch { NSAlert(error: error).runModal() }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Mode", selection: $session.mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 320).disabled(!idle)
                Spacer()
                if idle {
                    Button(session.mode == .viewer ? "Connect" : session.mode == .demo ? "Start demo" : "Listen") {
                        session.start()
                    }.buttonStyle(.borderedProminent)
                } else {
                    Button("Stop") { session.stop() }.buttonStyle(.borderedProminent).tint(.red)
                }
            }
            if session.mode != .viewer {
                HStack {
                    Picker("Display", selection: $session.selected) {
                        ForEach(session.displays) { display in
                            Text("\(display.name) · \(display.width) × \(display.height)").tag(display.id)
                        }
                    }
                    Toggle("Native pixels", isOn: $session.native)
                    if session.mode == .host {
                        Picker("Budget", selection: $session.budget) {
                            Text("Auto").tag(0.0)
                            ForEach([1, 2, 5, 10, 20, 50], id: \.self) { Text("\($0) Mbps").tag(Double($0)) }
                        }.frame(width: 165)
                    }
                }.disabled(!idle)
            }
            if session.mode == .host {
                if idle {
                    HStack {
                        Button(session.identityFile?.lastPathComponent ?? "Choose host identity…") {
                            let picker = NSOpenPanel()
                            picker.allowsMultipleSelection = false
                            if picker.runModal() == .OK { session.identityFile = picker.url }
                        }
                        SecureField("PKCS#12 password", text: $session.password)
                    }
                } else {
                    if session.phase == .listening && session.listenerReady {
                        TimelineView(.periodic(from: .now, by: 5)) { _ in
                            let hosts = Address.localHosts()
                            Text(hosts.isEmpty ? "No private LAN or VPN address found." :
                                 "LAN or VPN addresses · " + hosts.joined(separator: "   "))
                                .textSelection(.enabled)
                        }
                    }
                    Text("Host SHA-256 · Verify with viewer over a trusted channel").foregroundStyle(.secondary)
                    Text(session.fingerprint).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
            } else if session.mode == .viewer && idle {
                TextField("Host LAN or VPN address", text: $session.host)
                TextField("Verified host SHA-256 fingerprint", text: $session.pin)
            }
            if session.mode == .demo || (session.mode == .viewer && (session.image != nil || session.measurement != nil)) {
                HStack {
                    Picker("Workload", selection: $session.workload) {
                        ForEach(["Idle", "Typing", "Scrolling", "Video"], id: \.self) { Text($0) }
                    }.pickerStyle(.segmented).disabled(session.measurement != nil)
                    if session.mode == .demo {
                        Button("Reset counts") { session.resetStats() }
                    } else if session.measurement != nil {
                        Button("Finish measurement") { session.finishMeasurement() }
                    } else {
                        Button("Measure") { session.beginMeasurement() }
                    }
                }
            }
            HStack {
                Circle().fill(session.phase == .active ? Color.green : .secondary).frame(width: 9)
                Text(session.status).textSelection(.enabled)
                Spacer()
                if session.phase == .pending {
                    Text(session.code).font(.title.monospacedDigit())
                    if session.mode == .host {
                        Toggle("Allow control", isOn: $session.grant)
                        Button("Decline") { session.stop("Declined") }
                        Button("Approve") { session.approve() }.buttonStyle(.borderedProminent)
                    }
                }
            }
            ZStack {
                Color.black.opacity(0.88)
                if session.image != nil { Canvas(session: session) }
                else {
                    VStack(spacing: 16) {
                        Image(systemName: session.mode == .host ? "display.and.arrow.up" : "display")
                            .font(.system(size: 42))
                        Text(placeholder).font(.headline)
                    }.foregroundStyle(.white.opacity(0.8))
                }
            }.clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(session.stats.isEmpty ? "BGRA · sRGB · Lossless 64 × 64 tiles" : session.stats)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                if session.mode == .viewer && !session.measurements.isEmpty {
                    Spacer()
                    Button("Save CSV (\(session.measurements.count))") { saveMeasurements() }
                        .disabled(session.measurement != nil)
                }
            }
        }.padding(20)
    }

    var placeholder: String {
        if session.phase == .retrying { return "Disconnected" }
        switch session.mode {
        case .demo: return "Compare the reconstructed display with each captured frame"
        case .viewer: return "Connect to an approved Mac"
        case .host:
            if session.phase == .active { return session.control ? "Sharing with control · Stop to revoke" : "Sharing view only" }
            return "Screen capture starts after approval"
        }
    }
}
