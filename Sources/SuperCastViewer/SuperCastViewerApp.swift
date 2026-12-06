import AppKit
import SwiftUI

/// Owns app-quit ordering. Cmd-Q / closing the window / SIGINT / SIGTERM all go
/// through `applicationShouldTerminate`, which answers `.terminateLater`, lets the
/// capture thread stop the FPGA streams + close USB, then replies.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                DebugLog.line("app: signal \(sig) — graceful quit")
                // Not from inside this GCD block: .terminateLater spins a modal run
                // loop, and a main-queue block can't be re-entered → reply never runs.
                RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let session = CaptureSession.shared
        guard session.isCaptureThreadAlive else { return .terminateNow }
        if terminating { return .terminateLater }
        terminating = true
        DebugLog.line("app: quit requested while capturing — stopping U6T first")
        session.stopForTermination(timeout: 8.0) { _ in
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct SuperCastViewerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        let args = CommandLine.arguments
        if args.contains("--smoke") {
            let code = Self.runSmoke()
            exit(Int32(code))
        }
        if args.contains("--audio-probe") {
            exit(Int32(AudioProbe.run(args)))
        }
        if args.contains("--record-test") {
            exit(Int32(RecordProbe.run(args)))
        }
    }

    var body: some Scene {
        WindowGroup("SuperCast Viewer") {
            ContentView()
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }

    /// Headless bring-up through video pump (catches EP 0x81 overflow).
    private static func runSmoke() -> Int {
        func log(_ s: String) { FileHandle.standardError.write(Data("\(s)\n".utf8)) }
        log("smoke: open U6T…")
        do {
            let usb = try LibUSBDevice()
            let proto = SuperCastProtocol(usb: usb)
            log("smoke: initDevice…")
            do {
                try proto.initDevice()
            } catch {
                log("smoke: init FAIL evtBytes=\(proto.evtBytes) 9B=\(proto.evt9B) AD=\(proto.evtAD)")
                throw error
            }
            log("smoke: bus test OK evtBytes=\(proto.evtBytes) 9B=\(proto.evt9B) AD=\(proto.evtAD)")
            log("smoke: SiI HardwareInit…")
            try proto.siiHardwareInit()
            let st = try proto.siiRd(SC.sii0, 0x06)
            log("smoke: SiI0:06=\(String(format: "%02X", st)) SCDT/CKDT=\((st & 3) == 3)")
            guard (st & 3) == 3 else {
                throw USBError.proto("no HDMI signal for video smoke")
            }
            let fr = try proto.program1080p()
            try? proto.stopVideo()
            Thread.sleep(forTimeInterval: 0.03)
            usb.clearHalt(SC.epVideo)

            let queue = VideoChunkQueue(limit: 256)
            var bytes = 0
            try usb.startVideoPump { data in
                bytes += data.count
                queue.push(data)
            }
            Thread.sleep(forTimeInterval: 0.05)
            try proto.armVideo(frame: fr)

            let deadline = Date().addingTimeInterval(2.0)
            var got = 0
            while Date() < deadline {
                if let c = queue.pop(timeout: 0.1) {
                    got += c.count
                }
                if got >= SC.urbLinePair * 8 { break }
            }
            try? proto.stopVideo()
            usb.stopVideoPump()
            proto.stopBackground()
            usb.close()
            log("smoke: video bytes=\(got) (callback total≈\(bytes))")
            guard got > 0 else {
                throw USBError.proto("EP 0x81 produced no data")
            }
            log("smoke: PASS")
            return 0
        } catch {
            log("smoke: FAIL \(error.localizedDescription)")
            return 1
        }
    }
}
