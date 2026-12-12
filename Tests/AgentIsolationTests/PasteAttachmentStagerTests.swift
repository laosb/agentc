import AgentIsolation
import Foundation
import Testing

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

@Suite("PasteAttachmentStager")
struct PasteAttachmentStagerTests {
  private func makeTempDirectory(_ prefix: String = "agentc-paste-test") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test("Stages pasted image into neutral /tmp/attachments mount and preserves whitespace")
  func stagesPastedImage() throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let stagingDir = root.appendingPathComponent("staging")
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

    let imageURL = root.appendingPathComponent("rex-clipboard-08EF5E29.png")
    let payloadBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x42])
    try payloadBytes.write(to: imageURL)

    let stager = PasteAttachmentStager(hostStagingDirectory: stagingDir)
    let rewritten = stager.rewritePastePayload("\(imageURL.path) ")

    #expect(rewritten == "/tmp/attachments/attachment-1.png ")

    let stagedFile = stagingDir.appendingPathComponent("attachment-1.png")
    #expect(try Data(contentsOf: stagedFile) == payloadBytes)

    // Verify file is world-readable (0644) for non-root container user.
    var st = stat()
    #expect(stat(stagedFile.path, &st) == 0)
    #expect((st.st_mode & 0o777) == 0o644)
  }

  @Test("Handles quoted, backslash-escaped, file:// URL, and multi-file media pastes")
  func handlesVariousPathFormats() throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let stagingDir = root.appendingPathComponent("staging")
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

    let photoDir = root.appendingPathComponent("My Photos")
    try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)

    let imgURL = photoDir.appendingPathComponent("screen shot.png")
    let vidURL = photoDir.appendingPathComponent("demo clip.mp4")
    try Data("img".utf8).write(to: imgURL)
    try Data("vid".utf8).write(to: vidURL)

    let stager = PasteAttachmentStager(hostStagingDirectory: stagingDir)

    let escaped = imgURL.path.replacingOccurrences(of: " ", with: "\\ ")
    #expect(stager.rewritePastePayload(escaped) == "/tmp/attachments/attachment-1.png")

    // Re-pasting the same file deduplicates to the existing staged file.
    #expect(stager.rewritePastePayload("'\(imgURL.path)'") == "/tmp/attachments/attachment-1.png")
    #expect(
      stager.rewritePastePayload("\"\(imgURL.path)\"") == "/tmp/attachments/attachment-1.png")
    #expect(
      stager.rewritePastePayload(imgURL.absoluteString) == "/tmp/attachments/attachment-1.png")

    // Multi-file paste: existing image + new video.
    let multi = "'\(imgURL.path)' '\(vidURL.path)'"
    #expect(
      stager.rewritePastePayload(multi)
        == "/tmp/attachments/attachment-1.png /tmp/attachments/attachment-2.mp4")
  }

  @Test("Maps already-mounted workspace files without copying and respects excludeFolders")
  func mapsWorkspaceAndRespectsExclusions() throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let stagingDir = root.appendingPathComponent("staging")
    let workspaceDir = root.appendingPathComponent("project")
    let excludedDir = workspaceDir.appendingPathComponent("secrets")
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: excludedDir, withIntermediateDirectories: true)

    let insideImg = workspaceDir.appendingPathComponent("diagram.png")
    let excludedImg = excludedDir.appendingPathComponent("private.png")
    try Data("ok".utf8).write(to: insideImg)
    try Data("secret".utf8).write(to: excludedImg)

    let stager = PasteAttachmentStager(
      hostStagingDirectory: stagingDir,
      mountMappings: [
        PasteMountMapping(hostPrefix: workspaceDir.path, containerPrefix: "/workspace/project-123")
      ],
      excludedContainerPrefixes: ["/workspace/project-123/secrets"]
    )

    // File inside workspace is mapped directly, nothing copied to stagingDir.
    #expect(stager.rewritePastePayload(insideImg.path) == "/workspace/project-123/diagram.png")
    #expect(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path).isEmpty)

    // File inside excluded folder is neither mapped nor staged.
    #expect(stager.rewritePastePayload(excludedImg.path) == excludedImg.path)
    #expect(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path).isEmpty)
  }

  @Test("Fail-closed: never stages mixed prose, non-media files, directories, or oversized files")
  func failClosedSecurityBoundaries() throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let stagingDir = root.appendingPathComponent("staging")
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

    let imgURL = root.appendingPathComponent("ok.png")
    let envURL = root.appendingPathComponent(".env")
    let keyURL = root.appendingPathComponent("id_rsa")
    let pemURL = root.appendingPathComponent("cert.pem")
    let bigURL = root.appendingPathComponent("big.png")
    let subDir = root.appendingPathComponent("folder.png")

    try Data("img".utf8).write(to: imgURL)
    try Data("SECRET=1".utf8).write(to: envURL)
    try Data("KEY".utf8).write(to: keyURL)
    try Data("PEM".utf8).write(to: pemURL)
    try Data(repeating: 0xAA, count: 2048).write(to: bigURL)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

    let policy = PasteAttachmentPolicy(maxFileBytes: 1024, maxSessionBytes: 1500)
    let stager = PasteAttachmentStager(hostStagingDirectory: stagingDir, policy: policy)

    // Mixed log / prose containing a real image path must NOT trigger staging.
    let logLine = "Error reading \(imgURL.path)"
    #expect(stager.rewritePastePayload(logLine) == logLine)

    // Non-media / sensitive files must NOT be staged.
    #expect(stager.rewritePastePayload(envURL.path) == envURL.path)
    #expect(stager.rewritePastePayload(keyURL.path) == keyURL.path)
    #expect(stager.rewritePastePayload(pemURL.path) == pemURL.path)

    // Directory (even with .png extension) must NOT be staged.
    #expect(stager.rewritePastePayload(subDir.path) == subDir.path)

    // Oversized file must NOT be staged.
    #expect(stager.rewritePastePayload(bigURL.path) == bigURL.path)

    #expect(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path).isEmpty)
  }

  #if canImport(Darwin)
    @Test("Does not copy macOS extended attributes into staged files")
    func stripsExtendedAttributes() throws {
      let root = try makeTempDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let stagingDir = root.appendingPathComponent("staging")
      try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

      let imgURL = root.appendingPathComponent("shot.png")
      try Data("pngdata".utf8).write(to: imgURL)
      let xattrName = "com.apple.metadata:kMDItemWhereFroms"
      let xattrValue = Data("https://private.example.com".utf8)
      let rc = xattrValue.withUnsafeBytes { buf in
        setxattr(imgURL.path, xattrName, buf.baseAddress, buf.count, 0, 0)
      }
      #expect(rc == 0)

      let stager = PasteAttachmentStager(hostStagingDirectory: stagingDir)
      let rewritten = stager.rewritePastePayload(imgURL.path)
      #expect(rewritten == "/tmp/attachments/attachment-1.png")

      let stagedPath = stagingDir.appendingPathComponent("attachment-1.png").path
      #expect(getxattr(stagedPath, xattrName, nil, 0, 0, 0) == -1)
    }
  #endif

  @Test("BracketedPasteStdinTransform handles normal keys, ESC, arrow keys, split chunks, and large pastes")
  func bracketedPasteTransformStreaming() throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let stagingDir = root.appendingPathComponent("staging")
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

    let imgURL = root.appendingPathComponent("clip.png")
    try Data("clip".utf8).write(to: imgURL)

    let policy = PasteAttachmentPolicy(maxPasteBytes: 128)
    let stager = PasteAttachmentStager(hostStagingDirectory: stagingDir, policy: policy)
    let transform = BracketedPasteStdinTransform(stager: stager)

    // Normal text passes through immediately.
    #expect(transform.transform(Data("hello".utf8)) == Data("hello".utf8))
    #expect(transform.pendingFlushTimeoutMilliseconds == nil)

    // Arrow key passes through immediately.
    #expect(transform.transform(Data("\u{1B}[A".utf8)) == Data("\u{1B}[A".utf8))
    #expect(transform.pendingFlushTimeoutMilliseconds == nil)

    // Bare ESC buffers briefly, then flushes cleanly.
    #expect(transform.transform(Data([0x1B])).isEmpty)
    #expect(transform.pendingFlushTimeoutMilliseconds == 20)
    #expect(transform.flush() == Data([0x1B]))
    #expect(transform.pendingFlushTimeoutMilliseconds == nil)

    // Split bracketed paste across multiple chunks.
    let fullPaste = "\u{1B}[200~\(imgURL.path)\u{1B}[201~"
    let bytes = Array(fullPaste.utf8)
    var collected = Data()
    for i in stride(from: 0, to: bytes.count, by: 3) {
      let end = min(i + 3, bytes.count)
      collected.append(transform.transform(Data(bytes[i..<end])))
    }
    #expect(
      String(data: collected, encoding: .utf8)
        == "\u{1B}[200~/tmp/attachments/attachment-1.png\u{1B}[201~"
    )
    #expect(transform.pendingFlushTimeoutMilliseconds == nil)

    // Large paste (> maxPasteBytes) falls back to passthrough and recovers cleanly.
    let bigText = String(repeating: "a", count: 200)
    let bigPaste = "\u{1B}[200~\(bigText)\u{1B}[201~after"
    #expect(transform.transform(Data(bigPaste.utf8)) == Data(bigPaste.utf8))
    #expect(transform.pendingFlushTimeoutMilliseconds == nil)
  }

  @Test("AgentSession mounts /tmp/attachments read-only and attaches stdinTransform only for TTY")
  func agentSessionWiring() async throws {
    let root = try makeTempDirectory("agentc-session-paste")
    defer { try? FileManager.default.removeItem(at: root) }

    // Interactive TTY: mount present, stdinTransform present, cleaned up after wait().
    let ttyRuntime = MockRuntime(config: .init(storagePath: "/tmp"))
    let ttyConfig = IsolationConfig(
      image: "test:latest",
      profileHomeDir: root.appendingPathComponent("home"),
      workspace: root,
      configurationsDir: root,
      configurations: [],
      allocateTTY: true
    )
    let ttySession = AgentSession(config: ttyConfig, runtime: ttyRuntime)
    try await ttySession.start()
    let ttyContainer = try #require(ttyRuntime.lastContainerConfiguration)
    let attachmentMount = ttyContainer.mounts.first { $0.containerPath == "/tmp/attachments" }
    #expect(attachmentMount != nil)
    #expect(attachmentMount?.isReadOnly == true)
    #expect(ttyContainer.stdinTransform != nil)
    let hostStagingPath = try #require(attachmentMount?.hostPath)
    #expect(FileManager.default.fileExists(atPath: hostStagingPath))
    _ = try await ttySession.wait()
    #expect(!FileManager.default.fileExists(atPath: hostStagingPath))

    // Non-TTY: no attachment mount and no stdinTransform.
    let nonTTYRuntime = MockRuntime(config: .init(storagePath: "/tmp"))
    let nonTTYConfig = IsolationConfig(
      image: "test:latest",
      profileHomeDir: root.appendingPathComponent("home"),
      workspace: root,
      configurationsDir: root,
      configurations: [],
      allocateTTY: false
    )
    let nonTTYSession = AgentSession(config: nonTTYConfig, runtime: nonTTYRuntime)
    try await nonTTYSession.start()
    let nonTTYContainer = try #require(nonTTYRuntime.lastContainerConfiguration)
    #expect(!nonTTYContainer.mounts.contains { $0.containerPath == "/tmp/attachments" })
    #expect(nonTTYContainer.stdinTransform == nil)
    _ = try await nonTTYSession.wait()
  }

  @Test("Strips host screenshot names and local timestamps from staged filenames")
  func stripsHostScreenshotTimestamps() throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let stagingDir = root.appendingPathComponent("staging")
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

    let cnShot = root.appendingPathComponent("截屏2026-12-11 10.19.24.png")
    try Data("png".utf8).write(to: cnShot)

    let stager = PasteAttachmentStager(hostStagingDirectory: stagingDir)
    let rewritten = stager.rewritePastePayload("'\(cnShot.path)'")
    #expect(rewritten == "/tmp/attachments/attachment-1.png")
    #expect(!rewritten.contains("2026"))
    #expect(!rewritten.contains("10.19"))
  }

  @Test("PasteMetadataStripper removes PNG iCCP/pHYs/tEXt/eXIf and JPEG APP1/APP2/COM chunks")
  func stripsBinaryImageMetadata() {
    func pngChunk(_ type: String, payload: [UInt8]) -> [UInt8] {
      let len = UInt32(payload.count)
      return [
        UInt8((len >> 24) & 0xff), UInt8((len >> 16) & 0xff),
        UInt8((len >> 8) & 0xff), UInt8(len & 0xff),
      ] + Array(type.utf8) + payload + [0, 0, 0, 0]
    }
    let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    let png =
      pngSig
      + pngChunk("IHDR", payload: [0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0])
      + pngChunk("iCCP", payload: Array("Display P3".utf8))
      + pngChunk("pHYs", payload: [0, 0, 0x16, 0x25, 0, 0, 0x16, 0x25, 1])
      + pngChunk("tEXt", payload: Array("Software\0macOS".utf8))
      + pngChunk("eXIf", payload: Array("+08:00".utf8))
      + pngChunk("IDAT", payload: [1, 2, 3])
      + pngChunk("IEND", payload: [])

    let strippedPNG = PasteMetadataStripper.strip(png, ext: "png")
    let pngText = String(decoding: strippedPNG, as: UTF8.self)
    #expect(pngText.contains("IHDR"))
    #expect(pngText.contains("IDAT"))
    #expect(pngText.contains("IEND"))
    #expect(!pngText.contains("iCCP"))
    #expect(!pngText.contains("Display P3"))
    #expect(!pngText.contains("pHYs"))
    #expect(!pngText.contains("tEXt"))
    #expect(!pngText.contains("eXIf"))

    // Minimal JPEG with APP0 (kept), APP1 EXIF (dropped), APP2 ICC (dropped), COM (dropped), SOS..EOI (kept).
    func jpegSegment(_ marker: UInt8, body: [UInt8]) -> [UInt8] {
      let len = UInt16(body.count + 2)
      return [0xFF, marker, UInt8(len >> 8), UInt8(len & 0xFF)] + body
    }
    let jpeg: [UInt8] =
      [0xFF, 0xD8]
      + jpegSegment(0xE0, body: Array("JFIF\0".utf8))
      + jpegSegment(0xE1, body: Array("Exif\0\0+08:00 Apple".utf8))
      + jpegSegment(0xE2, body: Array("ICC_PROFILE Display P3".utf8))
      + jpegSegment(0xFE, body: Array("Created in Beijing".utf8))
      + [0xFF, 0xDA, 0x00, 0x02, 0xAA, 0xBB, 0xFF, 0xD9]

    let strippedJPEG = PasteMetadataStripper.strip(jpeg, ext: "jpg")
    let jpegText = String(decoding: strippedJPEG, as: UTF8.self)
    #expect(jpegText.contains("JFIF"))
    #expect(!jpegText.contains("Exif"))
    #expect(!jpegText.contains("+08:00"))
    #expect(!jpegText.contains("Display P3"))
    #expect(!jpegText.contains("Beijing"))
    #expect(strippedJPEG.suffix(2) == [0xFF, 0xD9])
  }
}
