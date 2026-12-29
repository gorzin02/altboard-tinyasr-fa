
import Combine
import Foundation

import UIKit

extension ModelDownloadService {

  func subscribeToDownloadEvents() {
    self.eventCancellable = BackgroundDownloadManager.shared.eventSubject
      .filter { event in
        switch event {
        case .progress(let type, _, _): type == .stt
        case .completed(let type, _, _): type == .stt
        case .failed(let type, _, _): type == .stt
        }
      }
      .receive(on: DispatchQueue.main)
      .sink { [weak self] event in
        self?.handleDownloadEvent(event)
      }
  }

  func enqueueDownload(variant: ModelVariant) async {
    // The TinyASR Persian model is not on the Altboard model server and is not a zip,
    // so it bypasses the manifest and the background downloader entirely.
    if variant.engine == .tinyASR {
      await self.downloadTinyASRModel(variant: variant)
      return
    }
    do {
      let manifest = try await self.fetchManifestCached()
      guard let entry = manifest.entry(for: variant) else {
        throw R2DownloadError.manifestMissingVariant(variant.rawValue)
      }

      let requiredBytes = ModelDiskReserve.requiredBytes(peak: entry.peakDiskBytes)
      if let available = ModelDiskReserve.availableBytes(), available < requiredBytes {
        throw R2DownloadError.insufficientDiskSpace
      }

      try ModelStorageManager.ensureRootExists()
      let destDir = ModelStorageManager.directory(for: variant)

      let metadata = DownloadMetadata(
        downloadType: .stt,
        variantRawValue: variant.rawValue,
        expectedSHA256: entry.sha256,
        sourceURL: entry.url,
        destinationDirectory: destDir,
        sizeBytes: entry.sizeBytes,
      )

      BackgroundDownloadManager.shared.enqueueDownload(metadata: metadata)
    } catch {
      self.variantStates[variant] = .error(message: localizedDownloadError(error))
      self.removeVariantFromPersistence(variant)
    }
  }

  private func downloadTinyASRModel(variant: ModelVariant) async {
    do {
      let requiredBytes = ModelDiskReserve.requiredBytes(peak: TinyASRModelSpec.totalSizeBytes)
      if let available = ModelDiskReserve.availableBytes(), available < requiredBytes {
        throw R2DownloadError.insufficientDiskSpace
      }

      try ModelStorageManager.ensureRootExists()
      let destDir = ModelStorageManager.directory(for: variant)
      try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

      var receivedBytes: Int64 = 0
      for file in TinyASRModelSpec.files {
        receivedBytes += try await self.downloadTinyASRFile(
          file,
          into: destDir,
          receivedBefore: receivedBytes,
        )
      }

      let modelReady = await self.loadModelAfterDownload(variant: variant)
      guard modelReady else { return }
      self.variantStates[variant] = .downloaded
      self.removeVariantFromPersistence(variant)
      self.autoSelectIfNeeded(variant: variant)
    } catch {
      // cancelDownload has already cleaned up and reset the state; do not overwrite it.
      guard !Task.isCancelled else { return }
      try? ModelStorageManager.delete(variant)
      self.variantStates[variant] = .error(message: localizedDownloadError(error))
      self.removeVariantFromPersistence(variant)
    }
  }

  private func downloadTinyASRFile(
    _ file: TinyASRModelSpec.File,
    into destDir: URL,
    receivedBefore: Int64,
  ) async throws -> Int64 {
    guard let url = URL(string: file.urlString) else {
      throw R2DownloadError.manifestMissingVariant(file.name)
    }
    let tempURL = destDir.appendingPathComponent(".\(file.name).part")
    try? FileManager.default.removeItem(at: tempURL)

    let received = try await TinyASRFileDownloader.download(
      from: url,
      to: tempURL,
      onProgress: { [weak self] fileBytes in
        Task { @MainActor [weak self] in
          self?.reportTinyASRProgress(receivedBytes: receivedBefore + fileBytes)
        }
      },
    )

    let actualHash = try BackgroundDownloadManager.computeSHA256(of: tempURL)
    guard actualHash == file.sha256 else {
      try? FileManager.default.removeItem(at: tempURL)
      throw R2DownloadError.sha256Mismatch(expected: file.sha256, actual: actualHash)
    }

    let destURL = destDir.appendingPathComponent(file.name)
    try? FileManager.default.removeItem(at: destURL)
    try FileManager.default.moveItem(at: tempURL, to: destURL)
    self.reportTinyASRProgress(receivedBytes: receivedBefore + received)
    return received
  }

  private func reportTinyASRProgress(receivedBytes: Int64) {
    let fraction = Double(receivedBytes) / Double(TinyASRModelSpec.totalSizeBytes)
    let capped = min(fraction, Self.downloadProgressCeiling)
    for variant in ModelVariant.allCases where variant.engine == .tinyASR {
      if case .downloading = self.variantStates[variant] {
        self.variantStates[variant] = .downloading(progress: capped)
      }
    }
  }

  func loadModelAfterDownload(variant: ModelVariant) async -> Bool {
    guard let modelLoader else {
      return false
    }

    guard let modelFolder = self.modelFolderURL(for: variant) else {
      try? ModelStorageManager.delete(variant)
      self.variantStates[variant] = .error(
        message: "Model failed to load. Tap Retry to try again."
      )
      self.removeVariantFromPersistence(variant)
      return false
    }

    let ceiling = Self.downloadProgressCeiling
    self.variantStates[variant] = .downloading(progress: ceiling)

    let animationTask = Task {
      var current = ceiling
      while !Task.isCancelled, current < 0.99 {
        try? await Task.sleep(for: .milliseconds(Self.loadingAnimationIntervalMs))
        guard !Task.isCancelled else { break }
        current = min(current + Self.loadingAnimationStep, 0.99)
        self.variantStates[variant] = .downloading(progress: current)
      }
    }

    let loaded = await modelLoader.loadModel(variant: variant, from: modelFolder)
    animationTask.cancel()

    if !loaded {
      try? ModelStorageManager.delete(variant)
      self.variantStates[variant] = .error(
        message: "Model failed to load. Tap Retry to try again."
      )
      self.removeVariantFromPersistence(variant)
      return false
    }
    return true
  }

  private func handleDownloadEvent(_ event: DownloadEvent) {
    switch event {
    case .progress(_, let variantRawValue, let fraction):
      guard let variant = ModelVariant(rawValue: variantRawValue) else { return }
      let capped = min(fraction, Self.downloadProgressCeiling)
      self.variantStates[variant] = .downloading(progress: capped)

    case .completed(_, let variantRawValue, _):
      guard let variant = ModelVariant(rawValue: variantRawValue) else { return }
      self.enqueueTasks[variant] = nil
      Task {
        let modelReady = await self.loadModelAfterDownload(variant: variant)
        guard modelReady else { return }
        self.variantStates[variant] = .downloaded
        self.removeVariantFromPersistence(variant)
        self.autoSelectIfNeeded(variant: variant)
      }

    case .failed(_, let variantRawValue, let error):
      guard let variant = ModelVariant(rawValue: variantRawValue) else { return }
      self.enqueueTasks[variant] = nil
      self.variantStates[variant] = .error(message: localizedDownloadError(error))
      self.removeVariantFromPersistence(variant)
    }
  }

  private func fetchManifestCached() async throws -> ModelManifest {
    if let cached = self.cachedManifest {
      return cached
    }
    let manifest = try await ManifestFetcher.fetch()
    self.cachedManifest = manifest
    return manifest
  }
}

func localizedDownloadError(_ error: Error) -> LocalizedStringResource {
  if case R2DownloadError.appTooOldForModel = error {
    return "Update Altboard to use this model."
  }
  if isOutOfSpaceError(error) {
    return "Not enough storage space. Free up space and try again."
  }
  if error is R2DownloadError {
    return "Download failed. Tap Retry to try again."
  }
  if error is ManifestError {
    return "Could not reach model server. Check your connection and try again."
  }
  let nsError = error as NSError
  if nsError.domain == NSURLErrorDomain {
    switch nsError.code {
    case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
      return "No internet connection. Check your network and try again."
    case NSURLErrorTimedOut:
      return "Download timed out. Try again later."
    default:
      return "Network error. Check your connection and try again."
    }
  }
  return "Download failed. Tap Retry to try again."
}

private func isOutOfSpaceError(_ error: Error) -> Bool {
  let posixStorageFull = 28

  func matches(_ error: Error, depth: Int) -> Bool {
    guard depth <= 4 else { return false }

    switch error {
    case R2DownloadError.extractionRanOutOfSpace, R2DownloadError.insufficientDiskSpace:
      return true
    case R2DownloadError.extractionFailed(let underlying), R2DownloadError.downloadFailed(let underlying):
      if matches(underlying, depth: depth + 1) { return true }
    default:
      break
    }

    let nsError = error as NSError
    if nsError.domain == NSPOSIXErrorDomain, nsError.code == posixStorageFull { return true }
    if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return true }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
      return matches(underlying, depth: depth + 1)
    }
    return false
  }

  return matches(error, depth: 0)
}

/// One foreground download with progress, for the TinyASR model files. The other engines
/// go through BackgroundDownloadManager, which expects a zip from the model server.
private final class TinyASRFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

  static func download(
    from url: URL,
    to destination: URL,
    onProgress: @escaping @Sendable (Int64) -> Void,
  ) async throws -> Int64 {
    let downloader = TinyASRFileDownloader(destination: destination, onProgress: onProgress)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        downloader.continuation = continuation
        let session = URLSession(configuration: .default, delegate: downloader, delegateQueue: nil)
        downloader.session = session
        downloader.task = session.downloadTask(with: url)
        downloader.task?.resume()
      }
    } onCancel: {
      downloader.task?.cancel()
    }
  }

  private init(destination: URL, onProgress: @escaping @Sendable (Int64) -> Void) {
    self.destination = destination
    self.onProgress = onProgress
  }

  private let destination: URL
  private let onProgress: @Sendable (Int64) -> Void
  private var session: URLSession?
  private var task: URLSessionDownloadTask?
  private var continuation: CheckedContinuation<Int64, Error>?
  private var receivedBytes: Int64 = 0
  private var moveError: Error?

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64,
  ) {
    self.receivedBytes = totalBytesWritten
    self.onProgress(totalBytesWritten)
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL,
  ) {
    if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
      self.moveError = R2DownloadError.downloadFailed(URLError(.badServerResponse))
      return
    }
    do {
      try FileManager.default.moveItem(at: location, to: self.destination)
    } catch {
      self.moveError = error
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    session.finishTasksAndInvalidate()
    let continuation = self.continuation
    self.continuation = nil
    if let error {
      try? FileManager.default.removeItem(at: self.destination)
      continuation?.resume(throwing: error)
    } else if let moveError {
      continuation?.resume(throwing: moveError)
    } else {
      continuation?.resume(returning: self.receivedBytes)
    }
  }
}
