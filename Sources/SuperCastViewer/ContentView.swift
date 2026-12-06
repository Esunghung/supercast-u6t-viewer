import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject private var session = CaptureSession.shared

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                PreviewView(sink: session.preview)
                    .opacity(showVideo ? 1 : 0)
                if !showVideo {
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

            Divider()
            recordBar
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
        }
        .frame(minWidth: 960, minHeight: 600)
        .onAppear {
            // `--autostart`: begin capture immediately (testing / kiosk use).
            if CommandLine.arguments.contains("--autostart"), session.state == .idle {
                session.start()
            }
        }
        .onChange(of: session.state) { _, newState in
            // `--autorecord <codec> [--record-secs N]`: record N s once streaming, then quit
            // (end-to-end test of the real capture → encoder path).
            let args = CommandLine.arguments
            guard newState == .streaming, let i = args.firstIndex(of: "--autorecord"), i + 1 < args.count
            else { return }
            let name = args[i + 1].lowercased()
            if let codec = RecordCodec.allCases.first(where: { $0.rawValue.lowercased().contains(name) }) {
                session.recordCodec = codec
            }
            let secs = args.firstIndex(of: "--record-secs").flatMap { j in
                j + 1 < args.count ? Double(args[j + 1]) : nil
            } ?? 5
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {  // let the fps meter settle
                session.startRecording()
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
                    session.stopRecording()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.terminate(nil) }
                }
            }
        }
        // Quit / window close teardown lives in AppDelegate.applicationShouldTerminate
        // (non-blocking .terminateLater). Closing the last window quits the app.
    }

    private var recordBar: some View {
        HStack(spacing: 12) {
            Button {
                session.toggleRecording()
            } label: {
                Label(session.isRecording ? "녹화 중지" : "녹화",
                      systemImage: session.isRecording ? "stop.circle.fill" : "record.circle")
            }
            .keyboardShortcut("r", modifiers: [.command])
            .buttonStyle(.bordered)
            .tint(session.isRecording ? .red : nil)
            .disabled(session.state != .streaming && !session.isRecording)
            .help("⌘R — Apple Silicon 하드웨어 인코더(VideoToolbox)로 녹화")

            Picker("코덱", selection: $session.recordCodec) {
                ForEach(RecordCodec.allCases) { codec in
                    Text(codec.rawValue).tag(codec)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 210)
            .disabled(session.isRecording)
            .help("ProRes → .mov + PCM (편집용, 용량 큼) · HEVC/H.264 → .mp4 + AAC 256k")

            Button {
                chooseFolder()
            } label: {
                Label(session.recordFolder.lastPathComponent, systemImage: "folder")
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .disabled(session.isRecording)
            .help(session.recordFolder.path)

            if session.isRecording {
                Circle().fill(.red).frame(width: 8, height: 8)
            }
            Text(session.recordStatus)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(session.isRecording ? .red : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()
            if let url = session.lastRecording, !session.isRecording {
                Button("Finder에서 보기") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = session.recordFolder
        panel.prompt = "선택"
        if panel.runModal() == .OK, let url = panel.url {
            session.recordFolder = url
        }
    }

    private var showVideo: Bool { session.hasVideo && session.state == .streaming }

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
