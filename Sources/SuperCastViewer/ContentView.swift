import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject private var session = CaptureSession.shared

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let image = session.frameImage {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    VStack(spacing: 12) {
                        Text("SuperCast Viewer")
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.9))
                        Text(placeholderSubtitle)
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                    }
                    .padding(40)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            HStack(spacing: 12) {
                statusPill
                Picker("해상도", selection: $session.resolution) {
                    ForEach(CaptureResolution.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 160)
                .disabled(session.state == .streaming || session.state == .connecting)
                .help("HDMI 소스와 같아야 합니다. Auto는 SiI DE를 따릅니다.")

                Picker("오디오", selection: $session.audioInput) {
                    ForEach(AudioInputSource.allCases) { src in
                        Text(src.rawValue).tag(src)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 140)
                .disabled(session.state == .streaming || session.state == .connecting)
                .help("HDMI 임베디드 PCM vs 컴포넌트/RCA 아날로그 LINE (RoseReg 0x26 bit1)")

                if let geo = session.activeGeometry {
                    Text("\(geo.label) · pair \(geo.linePairBytes)B")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()
                if session.state == .streaming {
                    Text(
                        session.audioKbps > 0
                            ? String(
                                format: "%.1f MB/s · %d f · aud %.0f KB/s %dHz",
                                session.mbps, session.frameCount, session.audioKbps, session.audioHz
                              )
                            : String(format: "%.1f MB/s · %d f · aud —", session.mbps, session.frameCount)
                    )
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Button(session.state == .streaming || session.state == .connecting ? "Stop" : "Start") {
                    if session.state == .streaming || session.state == .connecting {
                        session.stop()
                    } else {
                        session.start()
                    }
                }
                .keyboardShortcut(.space, modifiers: [])
                .buttonStyle(.borderedProminent)
                .tint(session.state == .streaming ? .red : .accentColor)
                .disabled(session.state == .connecting)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(minWidth: 960, minHeight: 600)
        .onAppear {
            // `--autostart`: begin capture immediately (testing / kiosk use).
            if CommandLine.arguments.contains("--autostart"), session.state == .idle {
                session.start()
            }
        }
        // Quit / window close teardown lives in AppDelegate.applicationShouldTerminate
        // (non-blocking .terminateLater). Closing the last window quits the app.
    }

    private var placeholderSubtitle: String {
        switch session.state {
        case .idle:
            return "04B4:00F6 · 해상도·오디오 입력 선택 후 Start"
        case .connecting:
            return session.statusText
        case .streaming:
            return session.statusText
        case .failed(let message):
            return message
        }
    }

    private var statusPill: some View {
        Text(session.statusText)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(statusColor.opacity(0.15), in: Capsule())
            .foregroundStyle(statusColor)
    }

    private var statusColor: Color {
        switch session.state {
        case .idle: return .secondary
        case .connecting: return .orange
        case .streaming: return .green
        case .failed: return .red
        }
    }
}
