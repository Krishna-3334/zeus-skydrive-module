// Only return candidate button positions. No screenshots or OCR transcripts on disk.
import Foundation
import Vision

let data = FileHandle.standardInput.readDataToEndOfFile()
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
request.recognitionLanguages = ["en-US"]
request.minimumTextHeight = 0.008
try VNImageRequestHandler(data: data, options: [:]).perform([request])
var ad = false
var candidates = [[String: Double]]()
for item in request.results ?? [] {
    guard let text = item.topCandidates(1).first, text.confidence >= 0.6 else { continue }
    let label = text.string.lowercased().trimmingCharacters(in: .whitespaces)
    if label.range(of: #"^(sponsored|ad[s]?\s*[·•:0-9]|advertisement)"#, options: .regularExpression) != nil { ad = true }
    let box = item.boundingBox
    guard box.midX > 0.35, box.midY < 0.75, box.width < 0.2, box.height < 0.08,
          label.range(of: #"^skip( ads?)?\s*[▶▸›»⏭>|]*$"#, options: .regularExpression) != nil else { continue }
    if label.hasPrefix("skip ad") { ad = true }
    candidates.append(["x": box.midX, "y": 1 - box.midY])
}
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: ad ? candidates : []))
