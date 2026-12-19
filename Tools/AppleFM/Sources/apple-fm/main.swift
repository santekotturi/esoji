import Foundation
import FoundationModels

// JSON lines in: {"prompt": "..."}; JSON lines out: {"text": "...", "seconds": 0.8}.
// First line out reports availability. Uses only the on-device model (SystemLanguageModel.default), never
// Private Cloud Compute, so nothing leaves the Mac.

func emit(_ obj: [String: Any]) {
    let d = try! JSONSerialization.data(withJSONObject: obj)
    FileHandle.standardOutput.write(d + Data("\n".utf8))
}

let model = SystemLanguageModel.default
switch model.availability {
case .available:
    emit(["available": true])
case .unavailable(let reason):
    emit(["available": false, "reason": String(describing: reason)])
    exit(0)
}

while let line = readLine() {
    guard let d = line.data(using: .utf8),
          let req = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let prompt = req["prompt"] as? String else { emit(["error": "bad request"]); continue }
    let t0 = Date()
    do {
        let session = LanguageModelSession(model: model)   // fresh session per query: the context window is small
        let r = try await session.respond(to: prompt)
        emit(["text": r.content, "seconds": Date().timeIntervalSince(t0)])
    } catch {
        emit(["text": "", "error": String(describing: error), "seconds": Date().timeIntervalSince(t0)])
    }
}
