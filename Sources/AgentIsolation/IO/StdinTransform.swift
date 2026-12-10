#if canImport(FoundationEssentials)
  import FoundationEssentials
#else
  import Foundation
#endif

/// Transforms container stdin bytes in place without changing terminal mode,
/// resize handling, or EOF ownership.
///
/// Implementations must be safe to call from runtime I/O threads and timers.
public protocol StdinTransform: Sendable {
  /// Transform an incoming chunk of stdin bytes.
  ///
  /// Returning empty `Data` indicates that the transform is buffering an
  /// incomplete sequence and waiting for subsequent bytes or a timeout flush.
  func transform(_ data: Data) -> Data

  /// Flush any pending buffered bytes (e.g., on timeout or stdin EOF).
  func flush() -> Data

  /// Delay in milliseconds before buffered bytes should be flushed if no new
  /// input arrives, or `nil` when nothing is waiting on a timeout.
  var pendingFlushTimeoutMilliseconds: Int? { get }
}
