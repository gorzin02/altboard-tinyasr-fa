import Foundation

/// The Shenava Rizeh v1.6 Persian model for the TinyASR engine. It is not hosted on the
/// Altboard model server, so it does not come through the manifest: these two files are
/// downloaded directly from Hugging Face and verified against the SHA256 digests the
/// Hugging Face API reports for them (checked 2026-12-29, repo revision
/// ba40e475ebb59484ef5ffbfdd7cb030848525e34).
enum TinyASRModelSpec {

  struct File: Sendable {
    let name: String
    let urlString: String
    let sha256: String
    let sizeBytes: Int64
  }

  static let modelFileName = "shenava-rizeh-v1.6.tzf"
  static let vadFileName = "silero_vad.onnx"

  /// TinyASR recognizes exactly one language per session; Shenava is Persian.
  static let languageCode = "fa"

  static let files: [File] = [
    File(
      name: modelFileName,
      urlString: "https://huggingface.co/Reza2kn/Shenava-Rizeh-v1.6/resolve/main/shenava-rizeh-v1.6.tzf",
      sha256: "df181fd7664592c013d0b8346f41331be16c50ddc7ddea8c38bbc3abe9965fc1",
      sizeBytes: 34_619_127,
    ),
    File(
      name: vadFileName,
      urlString: "https://huggingface.co/Reza2kn/Shenava-Rizeh-v1.6/resolve/main/silero_vad.onnx",
      sha256: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31",
      sizeBytes: 2_204_103,
    ),
  ]

  static var totalSizeBytes: Int64 {
    files.reduce(0) { $0 + $1.sizeBytes }
  }
}
