#if canImport(Containerization)
  import AgentIsolation
  import Containerization
  import Foundation
  import Synchronization

  struct ContainerizationReaderStream: Containerization.ReaderStream {
    private let reader: any AgentIsolation.ReaderStream

    init(_ reader: any AgentIsolation.ReaderStream) {
      self.reader = reader
    }

    @inlinable func stream() -> AsyncStream<Data> {
      reader.stream()
    }
  }

  struct ContainerizationWriter: Containerization.Writer {
    private let writer: any AgentIsolation.Writer

    init(_ writer: any AgentIsolation.Writer) {
      self.writer = writer
    }

    @inlinable func write(_ data: Data) throws {
      try writer.write(data)
    }

    @inlinable func close() throws {
      try writer.close()
    }
  }

  /// Wrap the already-configured streams, including Terminal, so observation
  /// leaves raw mode, resize handling, and EOF ownership with Containerization.
  struct ObservedContainerizationReader: Containerization.ReaderStream {
    let reader: any Containerization.ReaderStream
    let observe: @Sendable (Data) -> Void

    func stream() -> AsyncStream<Data> {
      let input = reader.stream()
      return AsyncStream { continuation in
        let task = Task {
          for await data in input {
            guard !Task.isCancelled else { break }
            observe(data)
            continuation.yield(data)
          }
          continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
      }
    }
  }

  struct ObservedContainerizationWriter: Containerization.Writer {
    let writer: any Containerization.Writer
    let observe: @Sendable (Data) -> Void

    func write(_ data: Data) throws {
      observe(data)
      try writer.write(data)
    }

    func close() throws { try writer.close() }
  }

  /// Wrap a `Containerization.ReaderStream` with an `AgentIsolation.StdinTransform`
  /// while keeping raw mode, resize handling, and EOF ownership with Containerization.
  struct TransformedContainerizationReader: Containerization.ReaderStream {
    let reader: any Containerization.ReaderStream
    let transform: any AgentIsolation.StdinTransform

    func stream() -> AsyncStream<Data> {
      let input = reader.stream()
      let transform = self.transform
      return AsyncStream { continuation in
        let flushGate = Mutex<Task<Void, Never>?>(nil)

        let task = Task {
          for await data in input {
            guard !Task.isCancelled else { break }
            flushGate.withLock { timer in
              timer?.cancel()
              timer = nil
            }
            let transformed = transform.transform(data)
            if !transformed.isEmpty {
              continuation.yield(transformed)
            }
            if let timeoutMs = transform.pendingFlushTimeoutMilliseconds {
              let timerTask = Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                flushGate.withLock { timer in
                  guard !Task.isCancelled else { return }
                  timer = nil
                  let flushed = transform.flush()
                  if !flushed.isEmpty {
                    continuation.yield(flushed)
                  }
                }
              }
              flushGate.withLock { $0 = timerTask }
            }
          }
          flushGate.withLock { timer in
            timer?.cancel()
            timer = nil
          }
          let trailing = transform.flush()
          if !trailing.isEmpty {
            continuation.yield(trailing)
          }
          continuation.finish()
        }
        continuation.onTermination = { _ in
          flushGate.withLock { timer in
            timer?.cancel()
            timer = nil
          }
          task.cancel()
        }
      }
    }
  }

#endif
