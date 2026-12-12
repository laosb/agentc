import Synchronization

#if canImport(FoundationEssentials)
  import FoundationEssentials
#else
  import Foundation
#endif

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Security and resource bounds for staging pasted host media into a session.
public struct PasteAttachmentPolicy: Sendable, Equatable {
  /// Neutral container mount path that does not expose agentc internals.
  public var containerMountPath: String

  /// Lowercase file extensions eligible for automatic staging when pasted.
  public var allowedExtensions: Set<String>

  /// Maximum size of a single staged file, in bytes.
  public var maxFileBytes: UInt64

  /// Maximum cumulative bytes staged across one session.
  public var maxSessionBytes: UInt64

  /// Maximum bracketed-paste byte length buffered before falling back to passthrough.
  public var maxPasteBytes: Int

  public static let defaultAllowedExtensions: Set<String> = [
    // Images
    "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "svg", "avif",
    "ico",
    // Video
    "mp4", "mov", "webm", "mkv", "m4v", "avi",
    // Audio
    "mp3", "wav", "m4a", "ogg", "flac", "aac", "opus",
    // Documents
    "pdf",
  ]

  public static let `default` = PasteAttachmentPolicy()

  public init(
    containerMountPath: String = "/tmp/attachments",
    allowedExtensions: Set<String> = PasteAttachmentPolicy.defaultAllowedExtensions,
    maxFileBytes: UInt64 = 100 * 1024 * 1024,
    maxSessionBytes: UInt64 = 500 * 1024 * 1024,
    maxPasteBytes: Int = 16 * 1024
  ) {
    self.containerMountPath = containerMountPath
    self.allowedExtensions = allowedExtensions
    self.maxFileBytes = maxFileBytes
    self.maxSessionBytes = maxSessionBytes
    self.maxPasteBytes = maxPasteBytes
  }
}

/// Maps an already-mounted host directory to its container destination.
public struct PasteMountMapping: Sendable, Equatable {
  public var hostPrefix: String
  public var containerPrefix: String

  public init(hostPrefix: String, containerPrefix: String) {
    self.hostPrefix = Self.normalizePrefix(hostPrefix)
    self.containerPrefix = Self.normalizePrefix(containerPrefix)
  }

  static func normalizePrefix(_ path: String) -> String {
    guard path.count > 1 else { return path }
    var result = path
    while result.count > 1 && result.hasSuffix("/") {
      result.removeLast()
    }
    return result
  }

  func map(hostPath: String) -> String? {
    if hostPath == hostPrefix {
      return containerPrefix
    }
    let prefixWithSlash = hostPrefix == "/" ? "/" : hostPrefix + "/"
    guard hostPath.hasPrefix(prefixWithSlash) else { return nil }
    let suffix = hostPath.dropFirst(prefixWithSlash.count)
    if containerPrefix == "/" {
      return "/" + suffix
    }
    return containerPrefix + "/" + suffix
  }
}

/// Stages explicitly pasted host media files into a session-private read-only mount
/// and rewrites pasted host paths to their container paths.
///
/// Design invariants:
/// - Never mounts `/var/folders` or arbitrary host directories.
/// - Only triggers when an entire bracketed paste consists exclusively of valid
///   absolute paths to existing regular files (never on mixed prose/logs/code).
/// - Only stages extensions in ``PasteAttachmentPolicy/allowedExtensions``.
/// - Copies pure file bytes (no macOS extended attributes) with mode `0644`.
public final class PasteAttachmentStager: Sendable {
  public let hostStagingDirectory: URL
  public let policy: PasteAttachmentPolicy
  private let mountMappings: [PasteMountMapping]
  private let excludedContainerPrefixes: [String]

  private struct FileIdentity: Hashable {
    var device: UInt64
    var inode: UInt64
    var size: UInt64
    var mtimeSec: Int64
    var mtimeNsec: Int64
  }

  private struct State {
    var nextSequence: Int = 1
    var totalStagedBytes: UInt64 = 0
    var stagedByIdentity: [FileIdentity: String] = [:]
  }

  private let state = Mutex(State())

  public init(
    hostStagingDirectory: URL,
    mountMappings: [PasteMountMapping] = [],
    excludedContainerPrefixes: [String] = [],
    policy: PasteAttachmentPolicy = .default
  ) {
    self.hostStagingDirectory = hostStagingDirectory
    // Longest hostPrefix first so nested mounts match most specifically.
    self.mountMappings = mountMappings.sorted { $0.hostPrefix.count > $1.hostPrefix.count }
    self.excludedContainerPrefixes = excludedContainerPrefixes.map {
      PasteMountMapping.normalizePrefix($0)
    }
    self.policy = policy
  }

  /// Inspect a bracketed-paste payload and rewrite host file paths to container paths
  /// when the entire payload consists solely of existing absolute file paths.
  public func rewritePastePayload(_ payload: String) -> String {
    guard !payload.isEmpty, !payload.contains("\0") else { return payload }

    // Preserve leading and trailing whitespace (e.g. trailing space from Finder/Rex).
    let leadingCount = payload.prefix(while: { $0.isWhitespace }).count
    let trailingCount = payload.reversed().prefix(while: { $0.isWhitespace }).count
    guard leadingCount + trailingCount < payload.count else { return payload }

    let startIdx = payload.index(payload.startIndex, offsetBy: leadingCount)
    let endIdx = payload.index(payload.endIndex, offsetBy: -trailingCount)
    let leading = String(payload[..<startIdx])
    let trailing = String(payload[endIdx...])
    let trimmed = String(payload[startIdx..<endIdx])

    guard let rawTokens = Self.tokenizePaths(trimmed), !rawTokens.isEmpty else {
      return payload
    }

    // Fail-closed: EVERY token in the paste must be a valid absolute path to an
    // existing regular file. Mixed prose, logs, or code will never pass this check.
    struct ValidatedToken {
      var originalToken: String
      var decodedPath: String
      var fileStat: stat
    }

    var validated: [ValidatedToken] = []
    validated.reserveCapacity(rawTokens.count)

    for raw in rawTokens {
      guard let path = Self.normalizeHostPath(raw.decoded),
        path.hasPrefix("/"),
        !path.contains("\0")
      else {
        return payload
      }
      var st = stat()
      guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
        return payload
      }
      validated.append(ValidatedToken(originalToken: raw.raw, decodedPath: path, fileStat: st))
    }

    var rewrittenTokens: [String] = []
    rewrittenTokens.reserveCapacity(validated.count)
    var didRewriteAny = false

    for item in validated {
      if let mapped = mapExistingMount(hostPath: item.decodedPath) {
        if isExcluded(containerPath: mapped) {
          // Never bypass excludeFolders via staging.
          rewrittenTokens.append(item.originalToken)
        } else {
          if mapped != item.decodedPath {
            didRewriteAny = true
          }
          rewrittenTokens.append(Self.shellEscapeIfNeeded(mapped))
        }
        continue
      }

      if let stagedContainerPath = stageFileIfAllowed(
        hostPath: item.decodedPath, fileStat: item.fileStat)
      {
        didRewriteAny = true
        rewrittenTokens.append(stagedContainerPath)
      } else {
        rewrittenTokens.append(item.originalToken)
      }
    }

    guard didRewriteAny else { return payload }
    return leading + rewrittenTokens.joined(separator: " ") + trailing
  }

  // MARK: - Mount & Exclusion Matching

  private func mapExistingMount(hostPath: String) -> String? {
    let canonical = AgentIsolationPathUtils.resolveSymlinksWithPlatformConsiderations(
      URL(fileURLWithPath: hostPath)
    ).path
    for mapping in mountMappings {
      if let mapped = mapping.map(hostPath: hostPath) {
        return mapped
      }
      if canonical != hostPath, let mapped = mapping.map(hostPath: canonical) {
        return mapped
      }
    }
    return nil
  }

  private func isExcluded(containerPath: String) -> Bool {
    for prefix in excludedContainerPrefixes {
      if containerPath == prefix || containerPath.hasPrefix(prefix + "/") {
        return true
      }
    }
    return false
  }

  // MARK: - Single-File Pure-Content Staging

  private func stageFileIfAllowed(hostPath: String, fileStat: stat) -> String? {
    let url = URL(fileURLWithPath: hostPath)
    let ext = url.pathExtension.lowercased()
    guard !ext.isEmpty, policy.allowedExtensions.contains(ext) else {
      return nil
    }

    guard fileStat.st_size >= 0 else { return nil }
    let fileSize = UInt64(fileStat.st_size)
    guard fileSize <= policy.maxFileBytes else { return nil }

    let identity = Self.fileIdentity(from: fileStat)
    if let existing = state.withLock({ $0.stagedByIdentity[identity] }) {
      return existing
    }

    // Reserve quota and sequence number atomically before copying.
    let reserved: (sequence: Int, filename: String)? = state.withLock { st in
      if st.stagedByIdentity[identity] != nil {
        return nil
      }
      guard st.totalStagedBytes + fileSize <= policy.maxSessionBytes else {
        return nil
      }
      let seq = st.nextSequence
      st.nextSequence += 1
      st.totalStagedBytes += fileSize
      let sanitized = Self.sanitizedFilename(sequence: seq, originalURL: url, ext: ext)
      return (seq, sanitized)
    }

    // Re-check cache in case another call raced on the same file.
    guard let (_, filename) = reserved else {
      return state.withLock { $0.stagedByIdentity[identity] }
    }

    let destURL = hostStagingDirectory.appendingPathComponent(filename)
    guard
      Self.copyPureBytes(
        from: hostPath, to: destURL.path, ext: ext, maxBytes: policy.maxFileBytes)
    else {
      _ = unlink(destURL.path)
      state.withLock { st in
        if st.totalStagedBytes >= fileSize {
          st.totalStagedBytes -= fileSize
        }
      }
      return nil
    }

    let containerPath =
      PasteMountMapping.normalizePrefix(policy.containerMountPath) + "/" + filename
    state.withLock { st in
      st.stagedByIdentity[identity] = containerPath
    }
    return containerPath
  }

  private static func fileIdentity(from st: stat) -> FileIdentity {
    #if canImport(Darwin)
      let sec = Int64(st.st_mtimespec.tv_sec)
      let nsec = Int64(st.st_mtimespec.tv_nsec)
    #else
      let sec = Int64(st.st_mtim.tv_sec)
      let nsec = Int64(st.st_mtim.tv_nsec)
    #endif
    return FileIdentity(
      device: UInt64(st.st_dev),
      inode: UInt64(st.st_ino),
      size: UInt64(st.st_size),
      mtimeSec: sec,
      mtimeNsec: nsec
    )
  }

  /// Build an opaque, neutral filename (`attachment-<seq>.<ext>`) so host screenshot
  /// names and local wall-clock timestamps never leak into the container.
  private static func sanitizedFilename(sequence: Int, originalURL _: URL, ext: String) -> String {
    return "attachment-\(sequence).\(ext)"
  }

  /// Copy only raw file bytes (no extended attributes / quarantine metadata) into a
  /// freshly created `0644` file readable by the non-root container user.
  /// For PNG and JPEG images, also strips embedded metadata chunks (Apple Display P3
  /// `iCCP`, Retina `pHYs`, EXIF `+08:00` timestamps/device tags, XMP, comments).
  private static func copyPureBytes(
    from sourcePath: String, to destPath: String, ext: String, maxBytes: UInt64
  ) -> Bool {
    let srcFD = open(sourcePath, O_RDONLY | O_CLOEXEC)
    guard srcFD >= 0 else { return false }
    defer { close(srcFD) }

    // Re-verify open fd is still a regular file.
    var st = stat()
    guard fstat(srcFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
      return false
    }

    let dstFD = open(destPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard dstFD >= 0 else { return false }
    defer { close(dstFD) }

    // Ensure container user can read regardless of host umask.
    _ = fchmod(dstFD, 0o644)

    if ext == "png" || ext == "jpg" || ext == "jpeg" {
      guard let raw = readAllBytes(from: srcFD, maxBytes: maxBytes) else { return false }
      let stripped = PasteMetadataStripper.strip(raw, ext: ext)
      return writeAllBytes(stripped, to: dstFD)
    }

    let chunkSize = 64 * 1024
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
    defer { buffer.deallocate() }

    var copied: UInt64 = 0
    while true {
      let bytesRead = read(srcFD, buffer, chunkSize)
      if bytesRead < 0 {
        if errno == EINTR { continue }
        return false
      }
      if bytesRead == 0 {
        return true
      }
      copied += UInt64(bytesRead)
      if copied > maxBytes {
        return false
      }
      var writtenTotal = 0
      while writtenTotal < bytesRead {
        let written = write(dstFD, buffer.advanced(by: writtenTotal), bytesRead - writtenTotal)
        if written < 0 {
          if errno == EINTR { continue }
          return false
        }
        guard written > 0 else { return false }
        writtenTotal += written
      }
    }
  }

  private static func readAllBytes(from fd: Int32, maxBytes: UInt64) -> [UInt8]? {
    let chunkSize = 64 * 1024
    var chunk = [UInt8](repeating: 0, count: chunkSize)
    var out: [UInt8] = []
    while true {
      let bytesRead = chunk.withUnsafeMutableBytes { buf in
        read(fd, buf.baseAddress, chunkSize)
      }
      if bytesRead < 0 {
        if errno == EINTR { continue }
        return nil
      }
      if bytesRead == 0 { return out }
      if UInt64(out.count) + UInt64(bytesRead) > maxBytes { return nil }
      out.append(contentsOf: chunk.prefix(bytesRead))
    }
  }

  private static func writeAllBytes(_ bytes: [UInt8], to fd: Int32) -> Bool {
    guard !bytes.isEmpty else { return true }
    return bytes.withUnsafeBytes { buf in
      guard let base = buf.baseAddress else { return false }
      var writtenTotal = 0
      while writtenTotal < bytes.count {
        let written = write(fd, base.advanced(by: writtenTotal), bytes.count - writtenTotal)
        if written < 0 {
          if errno == EINTR { continue }
          return false
        }
        guard written > 0 else { return false }
        writtenTotal += written
      }
      return true
    }
  }

  // MARK: - Path Tokenization

  private struct RawToken {
    var raw: String
    var decoded: String
  }

  /// Tokenize shell-style path lists (single/double quotes, backslash escapes,
  /// whitespace/newline separators). Returns `nil` on unterminated quotes.
  private static func tokenizePaths(_ input: String) -> [RawToken]? {
    var tokens: [RawToken] = []
    var rawCurrent = ""
    var decodedCurrent = ""
    var inToken = false
    var inSingleQuote = false
    var inDoubleQuote = false
    var escaping = false

    func flushToken() {
      if inToken {
        tokens.append(RawToken(raw: rawCurrent, decoded: decodedCurrent))
        rawCurrent = ""
        decodedCurrent = ""
        inToken = false
      }
    }

    for ch in input {
      if escaping {
        rawCurrent.append(ch)
        decodedCurrent.append(ch)
        escaping = false
        continue
      }

      if inSingleQuote {
        rawCurrent.append(ch)
        if ch == "'" {
          inSingleQuote = false
        } else {
          decodedCurrent.append(ch)
        }
        continue
      }

      if inDoubleQuote {
        rawCurrent.append(ch)
        if ch == "\\" {
          escaping = true
        } else if ch == "\"" {
          inDoubleQuote = false
        } else {
          decodedCurrent.append(ch)
        }
        continue
      }

      if ch.isWhitespace {
        flushToken()
        continue
      }

      inToken = true
      rawCurrent.append(ch)

      if ch == "\\" {
        escaping = true
      } else if ch == "'" {
        inSingleQuote = true
      } else if ch == "\"" {
        inDoubleQuote = true
      } else {
        decodedCurrent.append(ch)
      }
    }

    guard !inSingleQuote, !inDoubleQuote, !escaping else { return nil }
    flushToken()
    return tokens
  }

  private static func normalizeHostPath(_ token: String) -> String? {
    if token.hasPrefix("file://") {
      guard let url = URL(string: token), url.isFileURL else { return nil }
      return url.path
    }
    return token
  }

  private static func shellEscapeIfNeeded(_ path: String) -> String {
    let needsEscape = path.contains { ch in
      ch.isWhitespace || ch == "'" || ch == "\"" || ch == "\\" || ch == "(" || ch == ")"
        || ch == "&" || ch == ";" || ch == "$" || ch == "`"
    }
    guard needsEscape else { return path }
    var out = ""
    out.reserveCapacity(path.count + 4)
    for ch in path {
      if ch.isWhitespace || ch == "'" || ch == "\"" || ch == "\\" || ch == "(" || ch == ")"
        || ch == "&" || ch == ";" || ch == "$" || ch == "`"
      {
        out.append("\\")
      }
      out.append(ch)
    }
    return out
  }
}

/// Pure-Swift binary metadata stripper for pasted PNG and JPEG images.
/// Falls back to original bytes if an image is truncated or malformed.
public enum PasteMetadataStripper {
  private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
  // Drop Apple Display P3 ICC profile, Retina pHYs DPI, EXIF, timestamps, and text chunks.
  private static let strippedPNGChunks: Set<String> = [
    "iCCP", "eXIf", "tEXt", "zTXt", "iTXt", "tIME", "pHYs",
  ]

  public static func strip(_ bytes: [UInt8], ext: String) -> [UInt8] {
    switch ext.lowercased() {
    case "png":
      return stripPNG(bytes) ?? bytes
    case "jpg", "jpeg":
      return stripJPEG(bytes) ?? bytes
    default:
      return bytes
    }
  }

  private static func stripPNG(_ bytes: [UInt8]) -> [UInt8]? {
    guard bytes.count >= 8, Array(bytes.prefix(8)) == pngSignature else { return nil }
    var out = pngSignature
    out.reserveCapacity(bytes.count)
    var offset = 8
    var sawIEND = false
    while offset < bytes.count {
      guard offset + 12 <= bytes.count else { return nil }
      let length =
        Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8
        | Int(bytes[offset + 3])
      guard length >= 0, offset + 12 + length <= bytes.count else { return nil }
      let chunkEnd = offset + 12 + length
      let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
      if !strippedPNGChunks.contains(type) {
        out.append(contentsOf: bytes[offset..<chunkEnd])
      }
      offset = chunkEnd
      if type == "IEND" {
        sawIEND = true
        break
      }
    }
    return sawIEND ? out : nil
  }

  private static func stripJPEG(_ bytes: [UInt8]) -> [UInt8]? {
    guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
    var out: [UInt8] = [0xFF, 0xD8]
    out.reserveCapacity(bytes.count)
    var offset = 2
    while offset < bytes.count {
      guard bytes[offset] == 0xFF else { return nil }
      while offset < bytes.count && bytes[offset] == 0xFF { offset += 1 }
      guard offset < bytes.count else { return nil }
      let marker = bytes[offset]
      offset += 1

      // Start of Scan (SOS): copy marker + entropy-coded image data verbatim through EOI.
      if marker == 0xDA {
        out.append(0xFF)
        out.append(marker)
        out.append(contentsOf: bytes[offset...])
        return out
      }
      // End of Image (EOI) or standalone restart/TEM markers.
      if marker == 0xD9 {
        out.append(0xFF)
        out.append(marker)
        return out
      }
      if (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 {
        out.append(0xFF)
        out.append(marker)
        continue
      }

      guard offset + 2 <= bytes.count else { return nil }
      let segLen = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
      guard segLen >= 2, offset + segLen <= bytes.count else { return nil }
      let segEnd = offset + segLen

      // Drop APP1 (EXIF/XMP), APP2 (ICC), APP13 (IPTC), APP14 (Adobe), COM (comments).
      let shouldDrop =
        marker == 0xE1 || marker == 0xE2 || marker == 0xED || marker == 0xEE || marker == 0xFE
      if !shouldDrop {
        out.append(0xFF)
        out.append(marker)
        out.append(contentsOf: bytes[offset..<segEnd])
      }
      offset = segEnd
    }
    return out
  }
}

/// Stdin stream transform that intercepts terminal bracketed paste sequences
/// (`\x1b[200~ ... \x1b[201~`) and rewrites pasted host media paths through a
/// ``PasteAttachmentStager``.
///
/// Ordinary keystrokes pass through with zero buffering. A bare ESC (`0x1b`)
/// waits up to 20 ms to see whether `[200~` follows before flushing.
public final class BracketedPasteStdinTransform: StdinTransform, Sendable {
  private static let pasteStart: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]  // \x1b[200~
  private static let pasteEnd: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]  // \x1b[201~
  private static let startTimeoutMs = 20
  private static let pasteTimeoutMs = 2000

  private enum Mode {
    case normal
    case matchingStart(matched: Int)
    case inPaste(buffer: [UInt8], endMatched: Int)
    case passthroughPaste(endMatched: Int)
  }

  private let stager: PasteAttachmentStager
  private let maxPasteBytes: Int
  private let mode = Mutex<Mode>(.normal)

  public init(stager: PasteAttachmentStager) {
    self.stager = stager
    self.maxPasteBytes = stager.policy.maxPasteBytes
  }

  public var pendingFlushTimeoutMilliseconds: Int? {
    mode.withLock { current in
      switch current {
      case .normal, .passthroughPaste:
        return nil
      case .matchingStart:
        return Self.startTimeoutMs
      case .inPaste:
        return Self.pasteTimeoutMs
      }
    }
  }

  public func transform(_ data: Data) -> Data {
    guard !data.isEmpty else { return Data() }

    // Collect completed paste payloads under the lock, then run staging outside
    // the lock? Wait: ordering of stdin bytes must stay strictly FIFO, and
    // stdin has a single producer, so running staging synchronously preserves
    // exact byte order. To avoid holding the Mutex during file I/O, we collect
    // output segments and invoke stager outside the lock.
    var output = Data()
    output.reserveCapacity(data.count)

    var index = data.startIndex
    while index < data.endIndex {
      let result: (emitted: Data, completedPaste: [UInt8]?) = mode.withLock { current in
        var localOut = Data()
        while index < data.endIndex {
          let byte = data[index]
          index = data.index(after: index)

          switch current {
          case .normal:
            if byte == Self.pasteStart[0] {
              current = .matchingStart(matched: 1)
            } else {
              localOut.append(byte)
            }

          case .matchingStart(let matched):
            if byte == Self.pasteStart[matched] {
              let nextMatched = matched + 1
              if nextMatched == Self.pasteStart.count {
                current = .inPaste(buffer: [], endMatched: 0)
              } else {
                current = .matchingStart(matched: nextMatched)
              }
            } else {
              localOut.append(contentsOf: Self.pasteStart[..<matched])
              if byte == Self.pasteStart[0] {
                current = .matchingStart(matched: 1)
              } else {
                localOut.append(byte)
                current = .normal
              }
            }

          case .inPaste(var buffer, let endMatched):
            if byte == Self.pasteEnd[endMatched] {
              let nextEnd = endMatched + 1
              if nextEnd == Self.pasteEnd.count {
                current = .normal
                return (localOut, buffer)
              } else {
                current = .inPaste(buffer: buffer, endMatched: nextEnd)
              }
            } else {
              if endMatched > 0 {
                buffer.append(contentsOf: Self.pasteEnd[..<endMatched])
              }
              if byte == Self.pasteEnd[0] {
                current = .inPaste(buffer: buffer, endMatched: 1)
              } else {
                buffer.append(byte)
                if buffer.count > maxPasteBytes {
                  localOut.append(contentsOf: Self.pasteStart)
                  localOut.append(contentsOf: buffer)
                  current = .passthroughPaste(endMatched: 0)
                } else {
                  current = .inPaste(buffer: buffer, endMatched: 0)
                }
              }
            }

          case .passthroughPaste(let endMatched):
            localOut.append(byte)
            if byte == Self.pasteEnd[endMatched] {
              let nextEnd = endMatched + 1
              if nextEnd == Self.pasteEnd.count {
                current = .normal
              } else {
                current = .passthroughPaste(endMatched: nextEnd)
              }
            } else if byte == Self.pasteEnd[0] {
              current = .passthroughPaste(endMatched: 1)
            } else {
              current = .passthroughPaste(endMatched: 0)
            }
          }
        }
        return (localOut, nil)
      }

      if !result.emitted.isEmpty {
        output.append(result.emitted)
      }
      if let pasteBytes = result.completedPaste {
        output.append(contentsOf: Self.pasteStart)
        if let text = String(bytes: pasteBytes, encoding: .utf8) {
          let rewritten = stager.rewritePastePayload(text)
          output.append(contentsOf: rewritten.utf8)
        } else {
          output.append(contentsOf: pasteBytes)
        }
        output.append(contentsOf: Self.pasteEnd)
      }
    }

    return output
  }

  public func flush() -> Data {
    mode.withLock { current in
      switch current {
      case .normal, .passthroughPaste:
        return Data()
      case .matchingStart(let matched):
        current = .normal
        return Data(Self.pasteStart[..<matched])
      case .inPaste(let buffer, let endMatched):
        current = .normal
        var out = Data(Self.pasteStart)
        out.append(contentsOf: buffer)
        if endMatched > 0 {
          out.append(contentsOf: Self.pasteEnd[..<endMatched])
        }
        return out
      }
    }
  }
}
