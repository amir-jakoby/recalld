import AVFoundation
import AppKit

/// `--helper-window <text>`: a window that belongs to another process than Recalld, so Recalld
/// records it. Recalld leaves its own windows out, which is why the driver cannot draw this
/// inside the app it tests.
@MainActor
enum HelperWindow {
    /// What the window shows below the text it was given. Hebrew, to be read right to left.
    static let hebrew = "שלום עולם"

    static func run(_ text: String) -> Never {
        let app = NSApplication.shared
        // No Dock icon, and it never becomes the app in front.
        app.setActivationPolicy(.accessory)
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: min(1100, screen.width - 80), height: 360)
        let window = NSWindow(
            contentRect: CGRect(
                x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: size.width,
                height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "recalld-e2e fixture"
        window.backgroundColor = .white
        window.level = .floating
        window.isReleasedWhenClosed = false

        // Black on white and large: the plainest thing a text reader can be given.
        func label(_ string: String, _ font: NSFont, rightToLeft: Bool = false) -> NSTextField {
            let field = NSTextField(labelWithString: string)
            field.font = font
            field.textColor = .black
            field.alignment = .center
            field.baseWritingDirection = rightToLeft ? .rightToLeft : .leftToRight
            return field
        }
        let counter = label("0", .monospacedDigitSystemFont(ofSize: 22, weight: .regular))
        let stack = NSStackView(views: [
            label(text, .monospacedSystemFont(ofSize: 46, weight: .bold)),
            label(hebrew, .systemFont(ofSize: 54, weight: .bold), rightToLeft: true), counter,
        ])
        stack.orientation = .vertical
        stack.spacing = 26
        stack.edgeInsets = NSEdgeInsets(top: 40, left: 30, bottom: 40, right: 30)
        window.contentView = stack
        window.orderFrontRegardless()

        // A picture that never changes is saved once. The number keeps new frames coming.
        var ticks = 0
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                ticks += 1
                counter.stringValue = "\(ticks)"
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        app.run()
        exit(0)
    }
}

/// `--helper-audio <wav>`: plays one file in a loop from this process alone, so a tap on this
/// one pid hears it and nothing else. It stays silent until SIGUSR1: the driver sends that
/// once its tap is reading, and from then on macOS keeps the sound off the speakers.
@MainActor
enum HelperAudio {
    static func run(_ path: String) -> Never {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        do {
            let file = try AVAudioFile(forReading: URL(filePath: path))
            guard
                let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
            else { throw CocoaError(.fileReadCorruptFile) }
            try file.read(into: buffer)
            engine.attach(player)
            try engine.connectNode(player, to: engine.mainMixerNode, format: buffer.format)
            // Arm SIGUSR1 before engine.start() registers this PID with Core Audio; otherwise
            // the driver can signal right after discovering the PID and kill the helper.
            signal(SIGUSR1, SIG_IGN)
            let start = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
            start.setEventHandler {
                MainActor.assumeIsolated {
                    guard !player.isPlaying else { return }
                    player.scheduleBuffer(buffer, at: nil, options: .loops)
                    // A player that cannot start must not look like a tap that hears nothing.
                    do { try player.playAudio() } catch { exit(1) }
                }
            }
            start.resume()
            // Running, but with nothing scheduled. This is what makes the process known to Core Audio.
            try engine.start()
            print("ready")
            fflush(stdout)
            withExtendedLifetime(start) { RunLoop.main.run() }
        } catch {
            FileHandle.standardError.write(Data("recalld-e2e could not play the file\n".utf8))
            exit(1)
        }
        exit(0)
    }
}

/// A plain 48 kHz mono 16-bit WAV with one steady tone. The same bytes every time.
enum Tone {
    static let rate = 48_000
    static let frequency = 440.0

    static func write(to file: URL, seconds: Int = 4) throws {
        let count = rate * seconds
        var samples = [Int16](repeating: 0, count: count)
        // A quarter of full scale: -12 dBFS, far above the -50 dBFS that counts as silence.
        for index in 0..<count {
            samples[index] = Int16(8192 * sin(2 * Double.pi * frequency * Double(index) / Double(rate)))
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(UInt16(1))  // one channel
        append(UInt32(rate))
        append(UInt32(rate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(count * 2))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: file)
    }
}
