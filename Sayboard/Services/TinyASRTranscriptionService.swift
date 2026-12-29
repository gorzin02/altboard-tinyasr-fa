import Darwin
import Foundation

/// Owns a loaded TinyASR model pair (recognizer + VAD). The C objects are not thread-safe
/// per object, but a model may serve sessions from the caller's thread; this box is only
/// ever used by one transcription at a time and freed when the last reference goes away,
/// so an unload during transcription cannot pull the model out from under it.
private final class TinyASRModelsBox: @unchecked Sendable {
  let pointer: OpaquePointer

  init(pointer: OpaquePointer) {
    self.pointer = pointer
  }

  deinit {
    tinyasr_free(pointer)
  }
}

@MainActor
final class TinyASRTranscriptionService: ObservableObject {

  @Published private(set) var loadState = ModelLoadState.unloaded

  func transcribe(audioSamples: [Float]) async -> TranscriptionResult {
    guard let models, loadState == .loaded else {
      let state = String(describing: loadState)
      DiagnosticLog.write("tinyasr: ABORT — loadState=\(state)")
      return .failed("model not loaded (\(state))")
    }
    guard !audioSamples.isEmpty else { return .failed("no audio samples") }

    let result = await Task.detached(priority: .userInitiated) {
      Self.transcribeOffMain(models: models, audioSamples: audioSamples)
    }.value

    switch result {
    case .text:
      break
    case .noSpeech:
      DiagnosticLog.write("tinyasr: NO SPEECH — empty transcript")
    case .failed(let reason):
      DiagnosticLog.write("tinyasr: FAILED \(reason)")
    }
    return result
  }

  /// `directoryPath` is the variant's model folder, holding the .tzf recognizer and
  /// silero_vad.onnx side by side (see TinyASRModelSpec).
  func loadModel(from directoryPath: String) async {
    if let existing = self.loadTask {
      await existing.value
      return
    }

    self.loadGeneration += 1
    let expectedGen = self.loadGeneration
    self.loadState = .loading

    let task = Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
      let result = Self.loadOffMain(directoryPath: directoryPath)
      await MainActor.run { [weak self] in
        guard let self, expectedGen == self.loadGeneration else { return }
        switch result {
        case .success(let box):
          self.models = box
          self.loadState = .loaded
        case .failure(let failure):
          self.models = nil
          self.loadState = .error(failure.message)
        }
      }
    }
    self.loadTask = task
    await task.value
    self.loadTask = nil
  }

  func waitForLoad() async {
    guard let task = self.loadTask else { return }
    await task.value
  }

  func unloadModel() {
    self.loadGeneration += 1
    self.loadTask?.cancel()
    self.loadTask = nil
    self.models = nil
    self.loadState = .unloaded
  }

  private var models: TinyASRModelsBox?
  private var loadTask: Task<Void, Never>?
  private var loadGeneration = 0

  private nonisolated static func loadOffMain(
    directoryPath: String
  ) -> Result<TinyASRModelsBox, TinyASRLoadFailure> {
    let dir = URL(fileURLWithPath: directoryPath, isDirectory: true)
    let asrPath = dir.appendingPathComponent(TinyASRModelSpec.modelFileName).path
    let vadPath = dir.appendingPathComponent(TinyASRModelSpec.vadFileName).path

    var err = [CChar](repeating: 0, count: 512)
    guard let pointer = tinyasr_load_file(asrPath, vadPath, &err, err.count) else {
      let reason = String(decoding: err.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
      return .failure(TinyASRLoadFailure(message: reason.isEmpty ? "TinyASR model failed to load" : reason))
    }
    // Split the big steps over the performance cores, as the tinyasr.h Apple notes suggest.
    tinyasr_set_threads(pointer, UInt32(Self.performanceCoreCount()))
    return .success(TinyASRModelsBox(pointer: pointer))
  }

  private nonisolated static func performanceCoreCount() -> Int32 {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    if sysctlbyname("hw.perflevel0.physicalcpu", &value, &size, nil, 0) == 0, value > 0 {
      return value
    }
    return 1
  }

  private nonisolated static func transcribeOffMain(
    models: TinyASRModelsBox,
    audioSamples: [Float]
  ) -> TranscriptionResult {
    var err = [CChar](repeating: 0, count: 512)
    guard
      let file = tinyasr_file_new(models.pointer, TinyASRModelSpec.languageCode, 0, &err, err.count)
    else {
      let reason = String(decoding: err.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
      return .failed(reason.isEmpty ? "TinyASR session failed to start" : reason)
    }
    defer { tinyasr_file_free(file) }

    var words = [TinyASRWord]()
    // Feed five seconds at a time and drain finished pieces as they become ready.
    let chunkSize = 80_000
    var offset = 0
    while offset < audioSamples.count {
      let count = min(chunkSize, audioSamples.count - offset)
      audioSamples.withUnsafeBufferPointer { buffer in
        tinyasr_file_push(file, buffer.baseAddress?.advanced(by: offset), count)
      }
      words.append(contentsOf: Self.drain(file: file))
      offset += count
    }
    tinyasr_file_finish(file)
    words.append(contentsOf: Self.drain(file: file))

    let text = Self.joinWords(words)
    guard !text.isEmpty else { return .noSpeech }
    return .text(
      TranscriptionOutput(
        text: text,
        firstWordStart: words.first?.start,
        lastWordEnd: words.last?.end,
      )
    )
  }

  /// tinyasr_file_next returns a JSON array of {"text","start","end"} words (plus
  /// "join": true for a word written without a preceding space), or NULL when it needs
  /// more audio. The string is owned by the file object, so it is copied out at once.
  private nonisolated static func drain(file: OpaquePointer) -> [TinyASRWord] {
    var drained = [TinyASRWord]()
    while let jsonPointer = tinyasr_file_next(file) {
      let json = String(validatingCString: jsonPointer) ?? ""
      guard
        let data = json.data(using: .utf8),
        let parsed = try? JSONDecoder().decode([TinyASRWord].self, from: data)
      else {
        DiagnosticLog.write("tinyasr: unparseable piece JSON")
        break
      }
      drained.append(contentsOf: parsed)
    }
    return drained
  }

  private nonisolated static func joinWords(_ words: [TinyASRWord]) -> String {
    var text = ""
    for word in words where !word.text.isEmpty {
      if !text.isEmpty, word.join != true {
        text += " "
      }
      text += word.text
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

private struct TinyASRWord: Decodable {
  let text: String
  let start: Float
  let end: Float
  let join: Bool?
}

private struct TinyASRLoadFailure: Error, Sendable {
  let message: String
}
