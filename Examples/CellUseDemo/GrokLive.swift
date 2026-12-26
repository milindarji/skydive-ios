import AVFoundation
import CellUse
import CellUseRuntime
import DeviceHubClient
import Foundation
import Observation
import UIKit

@MainActor @Observable
final class GrokLive {
    private(set) var active = false
    private(set) var listening = false
    private(set) var message = ""
    private var run: Task<Void, Never>?
    private var generation = UUID()
    private let listener = GrokListener()
    private weak var model: ProbeModel?

    func start(_ model: ProbeModel, key: String) {
        guard !active, model.canArmControlDemo, model.session != nil,
              let frame = model.latestFrame, frame.image.height > frame.image.width else {
            message = "Connect your iPhone in portrait first."
            return
        }
        active = true
        listening = false
        message = "Connecting…"
        self.model = model
        let id = UUID()
        generation = id
        run = Task { await self.loop(model: model, key: key, id: id) }
    }

    func stop() {
        generation = UUID()
        run?.cancel()
        run = nil
        listener.stop()
        active = false
        listening = false
        message = ""
        model = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func background(_ background: Bool) {
        guard active else { return }
        if background { message = listening ? "Listening" : message }
    }

    private func loop(model: ProbeModel, key: String, id: UUID) async {
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw GlideError("Allow microphone access in Settings.")
            }
            try listener.start()
            listening = true
            message = "Listening"
            while !Task.isCancelled, generation == id {
                listening = true
                if message.isEmpty || message == "Working" || message == "Connecting…" { message = "Listening" }
                let wav = try await listener.nextUtterance()
                try Task.checkCancellation()
                guard generation == id else { return }
                listening = false
                message = "Working"
                let spoken = try await GrokClient.transcribe(wav: wav, key: key)
                try Task.checkCancellation()
                guard generation == id else { return }
                if spoken.isEmpty {
                    message = "I didn’t catch that."
                    continue
                }
                if Self.asksToStop(spoken) {
                    stop()
                    return
                }
                message = spoken
                try await perform(spoken, model: model, key: key, id: id)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == id else { return }
            let reason = error.localizedDescription
            stop()
            message = reason
        }
    }

    private func perform(_ request: String, model: ProbeModel, key: String, id: UUID) async throws {
        var history: [String] = []
        for _ in 0..<12 {
            try Task.checkCancellation()
            guard generation == id else { return }
            let before = model.latestFrame?.metadata.receivedAt
            let frame = try await freshFrame(model, after: nil)
            guard let jpeg = Self.jpeg(frame) else { throw GlideError("Couldn’t read the current screen.") }
            let decision = try await GrokClient.nextStep(key: key, request: request, history: history, jpeg: jpeg)
            try Task.checkCancellation()
            guard generation == id else { return }
            switch decision {
            case .listen(let reply):
                message = reply.isEmpty ? "Listening" : reply
                return
            case .stop:
                stop()
                return
            case .home:
                guard let session = model.session, model.inputReady else { throw GlideError("Phone control is not ready.") }
                try await session.command(.buttonTap(.home))
                history.append("home")
            case .tap(let x, let y):
                try await deliver(.tap(x: x, y: y), model: model, frame: frame)
                history.append("tap \(Self.short(x)),\(Self.short(y))")
            case .swipe(let fromX, let fromY, let toX, let toY):
                try await deliver(.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: 0.35), model: model, frame: frame)
                history.append("swipe")
            case .type(let text):
                try await deliver(.typeText(text), model: model, frame: frame)
                history.append("type")
            }
            _ = try await freshFrame(model, after: before)
            message = "Working"
            try await Task.sleep(for: .milliseconds(450))
        }
        message = "I stopped after several steps. Say the next request."
    }

    private func deliver(_ action: PhoneAction, model: ProbeModel, frame: RemoteDisplayFrame) async throws {
        guard let session = model.session, model.inputReady else { throw GlideError("Phone control is not ready.") }
        let width = frame.image.width
        let height = frame.image.height
        try await PhoneInputDelivery.deliver(action, settleVertical: true, contextIsValid: {
            model.inputReady && model.session?.id == session.id
        }, send: { event in
            try await session.command(CellUseRuntime.nativeCommand(event, width: width, height: height))
        })
    }

    private func freshFrame(_ model: ProbeModel, after: Date?) async throws -> RemoteDisplayFrame {
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            try Task.checkCancellation()
            if let frame = model.latestFrame,
               frame.image.height > frame.image.width,
               Date().timeIntervalSince(frame.metadata.receivedAt) < 1.5,
               after.map({ frame.metadata.receivedAt > $0 }) ?? true {
                return frame
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw GlideError("The screen did not update. Keep the iPhone unlocked and upright.")
    }

    private static func jpeg(_ frame: RemoteDisplayFrame) -> Data? {
        UIImage(cgImage: frame.image).jpegData(compressionQuality: 0.62)
    }

    private static func short(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private static func asksToStop(_ text: String) -> Bool {
        let words = text.lowercased()
        return words.contains("stop session") || words.contains("stop listening") || words == "stop"
    }
}

/// Captures microphone audio in the background and cuts one utterance at a time.
final class GrokListener: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var sampleRate: Double = 16_000
    private var speaking = false
    private var silentSamples = 0
    private var voicedSamples = 0
    private var waiter: CheckedContinuation<Data, Error>?

    func start() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
        try audio.setActive(true)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        sampleRate = 16_000
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, _ in
            self?.ingest(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        let pending = waiter
        waiter = nil
        samples.removeAll()
        speaking = false
        lock.unlock()
        pending?.resume(throwing: CancellationError())
    }

    func nextUtterance() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if waiter != nil {
                lock.unlock()
                continuation.resume(throwing: GlideError("Already listening."))
                return
            }
            waiter = continuation
            samples.removeAll()
            speaking = false
            silentSamples = 0
            voicedSamples = 0
            lock.unlock()
        }
    }

    private func ingest(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        let ratio = buffer.format.sampleRate / sampleRate
        var converted: [Int16] = []
        converted.reserveCapacity(Int(Double(count) / ratio) + 1)
        var index = 0.0
        var peak: Float = 0
        while Int(index) < count {
            let sample = channel[Int(index)]
            peak = max(peak, abs(sample))
            let clipped = max(-1, min(1, sample))
            converted.append(Int16(clipped * Float(Int16.max)))
            index += ratio
        }
        lock.lock()
        defer { lock.unlock() }
        guard waiter != nil else { return }
        let loud = peak > 0.045
        if loud {
            speaking = true
            silentSamples = 0
            voicedSamples += converted.count
            samples.append(contentsOf: converted)
        } else if speaking {
            silentSamples += converted.count
            samples.append(contentsOf: converted)
        }
        let maxSamples = Int(sampleRate * 12)
        let ended = speaking && silentSamples >= Int(sampleRate * 0.7) && voicedSamples >= Int(sampleRate * 0.25)
        if ended || samples.count >= maxSamples {
            let wav = Self.wav(samples, sampleRate: Int(sampleRate))
            samples.removeAll()
            speaking = false
            silentSamples = 0
            voicedSamples = 0
            let pending = waiter
            waiter = nil
            pending?.resume(returning: wav)
        }
    }

    private static func wav(_ samples: [Int16], sampleRate: Int) -> Data {
        let dataSize = samples.count * 2
        var data = Data()
        func ascii(_ value: String) { data.append(value.data(using: .ascii)!) }
        func u16(_ value: UInt16) { var value = value.littleEndian; data.append(Data(bytes: &value, count: 2)) }
        func u32(_ value: UInt32) { var value = value.littleEndian; data.append(Data(bytes: &value, count: 4)) }
        ascii("RIFF")
        u32(UInt32(36 + dataSize))
        ascii("WAVE")
        ascii("fmt ")
        u32(16)
        u16(1)
        u16(1)
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))
        u16(2)
        u16(16)
        ascii("data")
        u32(UInt32(dataSize))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
