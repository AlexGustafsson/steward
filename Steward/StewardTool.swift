import AppKit
import Foundation
import os

private let systemLogger = Logger(
  subsystem: Bundle.main.bundleIdentifier!, category: "Steward")

class StewardTool {
  private enum File {
    case fileHandle(FileHandle)
    case pipe(Pipe)
  }

  private protocol Stdin {
    var file: File { get }
    func wait() async throws
  }

  private struct Encoder<T: Encodable>: Stdin {
    private let pipe: Pipe
    private let task: Task<Void, Swift.Error>

    init(entries: [T]) {
      let pipe = Pipe()

      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601

      self.pipe = pipe
      self.task = Task {
        try await withCheckedThrowingContinuation { continuation in
          DispatchQueue.global().async {
            do {
              for entry in entries {
                let line = try encoder.encode(entry)
                try pipe.fileHandleForWriting.write(contentsOf: line)
                try pipe.fileHandleForWriting.write(contentsOf: "\n".data(using: .utf8)!)
              }
              try? pipe.fileHandleForWriting.close()
              continuation.resume()
            } catch {
              continuation.resume(throwing: error)
            }
          }
        }
      }
    }

    var file: File {
      return .pipe(self.pipe)
    }

    func wait() async throws {
      let _ = try await self.task.value
    }
  }

  private protocol Stdout {
    var file: File { get }
    func wait() async throws
  }

  private struct Decoder<T: Decodable>: Stdout {
    private let pipe: Pipe
    private let task: Task<[T], Swift.Error>

    init() {
      let pipe = Pipe()

      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601

      self.pipe = pipe
      self.task = Task {
        var entries = [T]()
        try await pipe.readLines { line in
          entries.append(try decoder.decode(T.self, from: line))
        }
        return entries
      }
    }

    var file: File {
      return .pipe(self.pipe)
    }

    func wait() async throws {
      let _ = try await self.task.value
    }

    func values() async throws -> [T] {
      return try await self.task.value
    }
  }

  private struct FileWriter: Stdout {
    private let fileHandle: FileHandle

    init(outputPath: URL) throws {
      FileManager.default.createFile(atPath: outputPath.path, contents: nil)

      self.fileHandle = try FileHandle(forWritingTo: outputPath)
    }

    var file: File {
      return .fileHandle(self.fileHandle)
    }

    func wait() async throws {
      // Do nothing
    }
  }

  private struct Buffer: Stdout {
    private let pipe: Pipe
    private let task: Task<[UInt8], Swift.Error>

    init() {
      let pipe = Pipe()

      self.pipe = pipe
      self.task = Task {
        try await withCheckedThrowingContinuation { continuation in
          let data = pipe.fileHandleForReading.readDataToEndOfFile()
          continuation.resume(returning: [UInt8](data))
        }
      }
    }

    var file: File {
      return .pipe(self.pipe)
    }

    func wait() async throws {
      let _ = try await self.task.value
    }

    func values() async throws -> [UInt8] {
      return try await self.task.value
    }
  }

  private protocol Stderr {
    var file: File { get }
    func wait() async throws
  }

  public struct DownloadProgress: Hashable {
    public var total: UInt64
    public var failures: UInt64
    public var successes: UInt64
    public var downloadedBytes: UInt64
    public var totalBytes: UInt64

    init?(fromEntry entry: LogEntry) {
      if case .number(let total) = entry.additionalProperties["total"] {
        self.total = UInt64(total)
      } else {
        return nil
      }

      if case .number(let failures) = entry.additionalProperties["failures"] {
        self.failures = UInt64(failures)
      } else {
        return nil
      }

      if case .number(let successes) = entry.additionalProperties["successes"] {
        self.successes = UInt64(successes)
      } else {
        return nil
      }

      if case .number(let downloadedBytes) = entry.additionalProperties["downloadedBytes"] {
        self.downloadedBytes = UInt64(downloadedBytes)
      } else {
        return nil
      }

      if case .number(let totalBytes) = entry.additionalProperties["totalBytes"] {
        self.totalBytes = UInt64(totalBytes)
      } else {
        return nil
      }
    }
  }

  public struct UploadProgress {
    public var total: UInt64
    public var failures: UInt64
    public var successes: UInt64
    public var uploadedBytes: UInt64
    public var totalBytes: UInt64

    init?(fromEntry entry: LogEntry) {
      if case .number(let total) = entry.additionalProperties["total"] {
        self.total = UInt64(total)
      } else {
        return nil
      }

      if case .number(let failures) = entry.additionalProperties["failures"] {
        self.failures = UInt64(failures)
      } else {
        return nil
      }

      if case .number(let successes) = entry.additionalProperties["successes"] {
        self.successes = UInt64(successes)
      } else {
        return nil
      }

      if case .number(let uploadedBytes) = entry.additionalProperties["uploadedBytes"] {
        self.uploadedBytes = UInt64(uploadedBytes)
      } else {
        return nil
      }

      if case .number(let totalBytes) = entry.additionalProperties["totalBytes"] {
        self.totalBytes = UInt64(totalBytes)
      } else {
        return nil
      }
    }
  }

  // TODO: Observable upload/download stats based on known log format?
  private struct Logger: Stderr {
    private let pipe: Pipe
    private let task: Task<Void, Swift.Error>

    init(
      onDownloadProgress: (@MainActor (DownloadProgress) -> Void)?,
      onUploadProgress: (@MainActor (UploadProgress) -> Void)?,
      onLog: (@MainActor (LogEntry) -> Void)?
    ) {
      let pipe = Pipe()

      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601

      self.pipe = pipe
      self.task = Task {
        try await pipe.readLines { line in
          let entry = try decoder.decode(LogEntry.self, from: line)

          // Log the line
          switch entry.level {
          case "DEBUG":
            systemLogger.debug("\(entry.msg, privacy: .public)")
          case "INFO":
            systemLogger.info("\(entry.msg, privacy: .public)")
          case "WARN":
            systemLogger.warning(
              "\(entry.msg, privacy: .public): \(entry.error ?? "", privacy: .public)")
          case "ERROR":
            systemLogger.error(
              "\(entry.msg, privacy: .public): \(entry.error ?? "", privacy: .public)")
          default:
            systemLogger.info("\(entry.msg, privacy: .public)")
          }

          // Pass the line
          if let onLog {
            Task { @MainActor in
              onLog(entry)
            }
          }

          // Try to interpret progress reporting
          switch entry.msg {
          case "Upload status":
            if let entry = UploadProgress(fromEntry: entry) {
              if let onUploadProgress {
                Task { @MainActor in
                  onUploadProgress(entry)
                }
              }
            }
          case "Download status":
            if let entry = DownloadProgress(fromEntry: entry) {
              if let onDownloadProgress {
                Task { @MainActor in
                  onDownloadProgress(entry)
                }
              }
            }
          default:
            break
          }
        }
      }
    }

    var file: File {
      return .pipe(self.pipe)
    }

    func wait() async throws {
      let _ = try await self.task.value
    }
  }

  enum Error: Swift.Error {
    case unexpectedError
    case indexError
    case duplicatesError
  }

  private static var url: URL {
    return Bundle.main.bundleURL
      .appendingPathComponent("Contents/MacOS/StewardTool")
  }

  private static func run(
    environment: [String: String], arguments: [String], stdin: StewardTool.Stdin?,
    stdout: StewardTool.Stdout?,
    stderr: StewardTool.Stderr?,
    statusInterval: TimeInterval? = nil,
  ) throws -> Task<Void, Swift.Error> {
    let process = Process()
    process.executableURL = self.url
    process.environment = environment
    process.arguments = arguments

    switch stdin?.file {
    case .fileHandle(let f):
      process.standardInput = f
    case .pipe(let p):
      process.standardInput = p
    case .none:
      break
    }

    switch stdout?.file {
    case .fileHandle(let f):
      process.standardOutput = f
    case .pipe(let p):
      process.standardOutput = p
    case .none:
      break
    }

    switch stderr?.file {
    case .fileHandle(let f):
      process.standardError = f
    case .pipe(let p):
      process.standardError = p
    case .none:
      break
    }

    try process.run()

    var timer: Timer? = nil
    if let statusInterval = statusInterval {
      timer = Timer.scheduledTimer(withTimeInterval: statusInterval, repeats: true) { _ in
        kill(process.processIdentifier, SIGINFO)
      }
    }

    return Task {
      defer {
        timer?.invalidate()
      }

      try await withTaskCancellationHandler {
        try await stdin?.wait()

        // Wait for the process to exit on a GCD thread to avoid blocking
        // Swift's cooperative thread pool
        try Task.checkCancellation()
        await withCheckedContinuation { continuation in
          DispatchQueue.global().async {
            process.waitUntilExit()
            continuation.resume()
          }
        }

        // Wait for both streams to exit in parallel
        try Task.checkCancellation()
        async let stdoutResult: Void = stdout?.wait() ?? ()
        async let stderrResult: Void = stderr?.wait() ?? ()
        try await stdoutResult
        try await stderrResult

        switch process.terminationStatus {
        case 0:
          break
        case 64:
          throw StewardTool.Error.indexError
        case 66:
          throw StewardTool.Error.duplicatesError
        default:
          throw StewardTool.Error.unexpectedError
        }
      } onCancel: {
        systemLogger.warning("StewardTool call was canceled")
        process.terminate()
      }
    }
  }

  // TODO: Return protocol for observable updates (which Logger implements)?
  public static func index(roots: [URL], onLog: @MainActor @escaping (LogEntry) -> Void) throws
    -> Task<[IndexEntry], Swift.Error>
  {
    let stdout = StewardTool.Decoder<IndexEntry>()
    let task = try self.run(
      environment: [:],
      arguments: ["--verbose", "index"] + roots.map({ x in x.path(percentEncoded: false) }),
      stdin: nil,
      stdout: stdout,
      stderr: StewardTool.Logger(onDownloadProgress: nil, onUploadProgress: nil, onLog: onLog),
    )

    return Task {
      try await withTaskCancellationHandler {
        let _ = try await task.value
        return try await stdout.values()
      } onCancel: {
        task.cancel()
      }
    }
  }

  public static func upload(
    root: URL, entries: [IndexEntry], force: Bool,
    onProgress: @MainActor @escaping (UploadProgress) -> Void,
    onLog: @MainActor @escaping (LogEntry) -> Void
  ) throws -> Task<String, Swift.Error> {
    guard let credentials = try GetCredentials() else {
      throw Error.unexpectedError
    }

    let stdout = StewardTool.Buffer()
    let logger = StewardTool.Logger(
      onDownloadProgress: nil, onUploadProgress: onProgress, onLog: onLog)

    let task = try self.run(
      environment: [
        "B2_REGION": credentials.region,
        "B2_KEY": credentials.key,
        "B2_SECRET": credentials.secret,
      ],
      arguments: [
        "--verbose", "upload", "--from", root.path(percentEncoded: false), "--to",
        credentials.bucket,
      ] + (force ? ["--force"] : []) + ["-"],
      stdin: StewardTool.Encoder(entries: entries),
      stdout: stdout,
      stderr: logger,
      statusInterval: 5.0,
    )

    return Task {
      try await withTaskCancellationHandler {
        let _ = try await task.value
        return try await String(bytes: stdout.values(), encoding: .utf8)!.trimmingCharacters(
          in: .whitespacesAndNewlines)
      } onCancel: {
        task.cancel()
      }
    }
  }

  public static func uploadIndex(
    entries: [IndexEntry],
    onLog: @MainActor @escaping (LogEntry) -> Void
  ) throws -> Task<String, Swift.Error> {
    guard let credentials = try GetCredentials() else {
      throw Error.unexpectedError
    }

    let stdout = StewardTool.Buffer()
    let logger = StewardTool.Logger(onDownloadProgress: nil, onUploadProgress: nil, onLog: onLog)

    let task = try self.run(
      environment: [
        "B2_REGION": credentials.region,
        "B2_KEY": credentials.key,
        "B2_SECRET": credentials.secret,
      ],
      arguments: [
        "--verbose", "upload-index", "--to",
        credentials.bucket,
        "-",
      ],
      stdin: StewardTool.Encoder(entries: entries),
      stdout: stdout,
      stderr: logger,
    )

    return Task {
      try await withTaskCancellationHandler {
        let _ = try await task.value
        return try await String(bytes: stdout.values(), encoding: .utf8)!.trimmingCharacters(
          in: .whitespacesAndNewlines)
      } onCancel: {
        task.cancel()
      }
    }
  }

  public static func diff(
    local: URL, remote: [IndexEntry], onLog: @MainActor @escaping (LogEntry) -> Void
  )
    throws -> Task<[IndexEntry], Swift.Error>
  {
    let stdout = StewardTool.Decoder<IndexEntry>()
    let task = try self.run(
      environment: [:],
      arguments: [
        "--verbose", "diff", "--output", "remote-only", local.path(percentEncoded: false),
        "/dev/stdin",
      ],
      stdin: StewardTool.Encoder(entries: remote),
      stdout: stdout,
      stderr: StewardTool.Logger(onDownloadProgress: nil, onUploadProgress: nil, onLog: onLog),
    )

    return Task {
      try await withTaskCancellationHandler {
        let _ = try await task.value
        return try await stdout.values().sorted(using: KeyPathComparator(\IndexEntry.sortKey))
      } onCancel: {
        task.cancel()
      }
    }
  }

  public static func lint(
    entries: [IndexEntry],
    onLog: @MainActor @escaping (LogEntry) -> Void
  ) throws -> Task<Sarif, Swift.Error> {
    let stdout = StewardTool.Buffer()

    let task = try self.run(
      environment: [:],
      arguments: [
        "--verbose", "lint", "/dev/stdin",
      ],
      stdin: StewardTool.Encoder(entries: entries),
      stdout: stdout,
      stderr: StewardTool.Logger(onDownloadProgress: nil, onUploadProgress: nil, onLog: onLog),
    )

    return Task {
      try await withTaskCancellationHandler {
        let _ = try await task.value

        let decoder = JSONDecoder()
        return try decoder.decode(Sarif.self, from: Data(try await stdout.values()))
      } onCancel: {
        task.cancel()
      }
    }
  }

  public static func downloadIndex(id: String, _ onLog: @MainActor @escaping (LogEntry) -> Void)
    throws -> (Task<[IndexEntry], Swift.Error>)
  {
    guard let credentials = try GetCredentials() else {
      throw Error.unexpectedError
    }

    let stdout = StewardTool.Decoder<IndexEntry>()
    let task = try self.run(
      environment: [
        "B2_REGION": credentials.region,
        "B2_KEY": credentials.key,
        "B2_SECRET": credentials.secret,
      ],
      arguments: [
        "--verbose", "download-index", "--from", credentials.bucket, id,
      ],
      stdin: nil,
      stdout: stdout,
      stderr: StewardTool.Logger(onDownloadProgress: nil, onUploadProgress: nil, onLog: onLog),
    )

    return Task {
      try await withTaskCancellationHandler {
        let _ = try await task.value
        return try await stdout.values().sorted(using: KeyPathComparator(\IndexEntry.sortKey))
      } onCancel: {
        task.cancel()
      }
    }
  }

  public static func download(
    root: URL, entries: [IndexEntry], force: Bool,
    onProgress: @MainActor @escaping (DownloadProgress) -> Void,
    onLog: @MainActor @escaping (LogEntry) -> Void
  ) throws -> (Task<Void, Swift.Error>) {
    guard let credentials = try GetCredentials() else {
      throw Error.unexpectedError
    }

    let logger = StewardTool.Logger(
      onDownloadProgress: onProgress, onUploadProgress: nil, onLog: onLog)

    return try self.run(
      environment: [
        "B2_REGION": credentials.region,
        "B2_KEY": credentials.key,
        "B2_SECRET": credentials.secret,
      ],
      arguments: [
        "--verbose", "download", "--from", credentials.bucket, "--to",
        root.path(percentEncoded: false),
      ] + (force ? ["--force"] : []) + ["-"],
      stdin: StewardTool.Encoder(entries: entries),
      stdout: nil,
      stderr: logger,
      statusInterval: 5.0,
    )
  }
}

func readIndex(from url: URL) throws -> Task<[IndexEntry], Error> {
  let handle = try FileHandle(forReadingFrom: url)

  return Task {
    var entries = [IndexEntry]()

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    for try await line in handle.bytes.lines {
      let entry = try decoder.decode(IndexEntry.self, from: line.data(using: .utf8)!)
      entries.append(entry)
    }

    return entries.sorted(using: KeyPathComparator(\IndexEntry.sortKey))
  }
}

func saveIndex(entries: [IndexEntry]) throws {
  let savePanel = NSSavePanel()
  savePanel.canCreateDirectories = true
  savePanel.showsContentTypes = true
  savePanel.showsTagField = false
  savePanel.nameFieldStringValue = "index"
  savePanel.allowedContentTypes = [.json]

  guard savePanel.runModal() == .OK, let url = savePanel.url else {
    return
  }

  let encoder = JSONEncoder()
  encoder.dateEncodingStrategy = .iso8601

  FileManager.default.createFile(atPath: url.path, contents: nil)

  let handle = try FileHandle(forWritingTo: url)
  defer { try? handle.close() }

  for entry in entries {
    try handle.write(contentsOf: encoder.encode(entry))
    try handle.write(contentsOf: Data([0x0A]))
  }
}

extension StewardTool.Error: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .unexpectedError:
      return NSLocalizedString("An unexpected error occurred", comment: "Check logs for details")
    case .indexError:
      return NSLocalizedString("Failed to read the index", comment: "Make sure the index exists")
    case .duplicatesError:
      return NSLocalizedString(
        "The index contains duplicates", comment: "Index with duplicates cannot be downloaded")
    }
  }
}
