import Foundation
import AVFoundation
import Speech
import SkydriveAppCore

/// Apple Speech + AVAudioEngine. Audio buffers go straight from the microphone tap into the recognition request
/// and are not stored. On-device only by default: when this Mac can't recognise the current language on-device,
/// listening is refused unless the user allowed Apple's speech servers in Settings (then audio goes to Apple).
final class AppleSpeechEngine: SpeechEngine, @unchecked Sendable {
    private let audio = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapped = false
    private(set) var onDevice = false
    var allowServer: () -> Bool = { UserDefaults.standard.bool(forKey: "voiceAllowServer") }

    func authorize(_ done: @escaping @Sendable (String?) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else {
                done(status == .denied || status == .restricted
                     ? "Speech recognition is off for Zeus Skydrive. Allow it in System Settings › Privacy & Security › Speech Recognition."
                     : "Speech recognition isn't available.")
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                done(ok ? nil : "Microphone access is off for Zeus Skydrive. Allow it in System Settings › Privacy & Security › Microphone.")
            }
        }
    }

    func start(onPartial: @escaping @Sendable (String) -> Void, onFinal: @escaping @Sendable (String) -> Void,
               onError: @escaping @Sendable (String) -> Void) throws {
        cancel()
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else { throw VoiceError("speech recognition isn't available right now") }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true // honoured only because supportsOnDeviceRecognition is true
            onDevice = true
        } else if allowServer() {
            onDevice = false
        } else {
            throw VoiceError("on-device recognition isn't available for \(recognizer.locale.identifier) on this Mac. You can allow Apple's speech servers in Settings › AI › Voice")
        }
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw VoiceError("no microphone input is available on this Mac")
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buf, _ in req.append(buf) }
        tapped = true
        audio.prepare()
        try audio.start()
        request = req
        task = recognizer.recognitionTask(with: req) { result, error in
            if let r = result {
                let text = r.bestTranscription.formattedString
                if r.isFinal { onFinal(text) } else { onPartial(text) }
            } else if let error {
                onError("Speech recognition stopped: \(error.localizedDescription)")
            }
        }
    }

    func finish() {
        stopAudio()
        request?.endAudio()
    }

    func cancel() {
        stopAudio()
        task?.cancel(); task = nil
        request = nil
    }

    private func stopAudio() {
        if audio.isRunning { audio.stop() }
        if tapped { audio.inputNode.removeTap(onBus: 0); tapped = false }
    }
}

struct VoiceError: LocalizedError { let errorDescription: String?; init(_ s: String) { errorDescription = s } }
