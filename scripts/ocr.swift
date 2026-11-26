// Prints the text macOS Vision recognizes in an image, one line per observation.
// Used by record-flows.sh to read results off simulator screenshots of real websites,
// where XCUITest can't inspect the page (see UITests/README.md).
//
//   swift scripts/ocr.swift screenshot.png
import Foundation
import Vision

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: ocr.swift IMAGE\n".data(using: .utf8)!)
    exit(2)
}
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
// Keep a stuck Vision request from stopping the whole recording.
DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
    FileHandle.standardError.write(Data("OCR timed out\n".utf8))
    exit(1)
}
do {
    // The system-selected Neural Engine can stall while compiling its OCR model.
    // Accurate CPU recognition is fast enough for simulator screenshots.
    for (stage, devices) in try request.supportedComputeStageDevices {
        let cpu = devices.first { device in
            if case .cpu = device { return true }
            return false
        }
        if let cpu { request.setComputeDevice(cpu, for: stage) }
    }
    try VNImageRequestHandler(url: url).perform([request])
} catch {
    FileHandle.standardError.write("OCR failed: \(error)\n".data(using: .utf8)!)
    exit(1)
}
for observation in request.results ?? [] {
    if let text = observation.topCandidates(1).first?.string { print(text) }
}
