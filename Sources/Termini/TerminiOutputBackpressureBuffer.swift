//
//  TerminiOutputBackpressureBuffer.swift
//  Termini
//

import Foundation

/// Ordered, bounded buffer in front of a send function that can refuse bytes.
///
/// Ghostty's non-blocking output call (`ghostty_surface_process_output_try`)
/// returns false, queuing nothing, when the surface's IO mailbox is full. The
/// caller keeps the bytes and retries once the app has ticked. This type owns
/// that rule: bytes reach `send` strictly in arrival order, new output never
/// passes buffered output, and a send that refuses leaves its bytes buffered.
///
/// The buffer is bounded. Past `capacity` it keeps the newest bytes and counts
/// what it discarded, so a stalled surface cannot grow memory without limit.
///
/// A value type with no Ghostty or UI dependency, so the policy tests without
/// GhosttyKit. It is not thread safe; the surface's producer thread owns it.
struct TerminiOutputBackpressureBuffer {
    /// Offers one chunk to the consumer. Returns true when the whole chunk was
    /// accepted, false when none of it was.
    typealias Send = (UnsafeRawBufferPointer) -> Bool

    static let defaultCapacity = 8 * 1024 * 1024
    static let defaultChunkSize = 64 * 1024
    /// Delays before consecutive retries: the next runloop turn first, then a
    /// few milliseconds, so a full mailbox never spins the main thread.
    static let retryDelays: [TimeInterval] = [0, 0.002, 0.004, 0.008, 0.016]

    let capacity: Int
    let chunkSize: Int

    private var bytes: [UInt8] = []
    private var head = 0
    private var failedAttempts = 0
    private var hasReportedDrop = false

    /// Total bytes discarded because the buffer was over `capacity`.
    private(set) var droppedByteCount = 0

    init(
        capacity: Int = TerminiOutputBackpressureBuffer.defaultCapacity,
        chunkSize: Int = TerminiOutputBackpressureBuffer.defaultChunkSize
    ) {
        self.capacity = max(1, capacity)
        self.chunkSize = max(1, chunkSize)
    }

    var count: Int { bytes.count - head }
    var isEmpty: Bool { count == 0 }

    /// How long to wait before the next retry, given the refusals since the
    /// last accepted chunk.
    var retryDelay: TimeInterval {
        let index = min(max(failedAttempts - 1, 0), Self.retryDelays.count - 1)
        return Self.retryDelays[index]
    }

    /// Keeps `data` behind everything already buffered without sending it.
    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        if data.count >= capacity {
            droppedByteCount += count + (data.count - capacity)
            bytes = Array(data.suffix(capacity))
            head = 0
            return
        }
        bytes.append(contentsOf: data)
        let overflow = count - capacity
        if overflow > 0 {
            head += overflow
            droppedByteCount += overflow
        }
        compactIfNeeded()
    }

    /// Sends `data` after anything already buffered. Returns the number of
    /// bytes `send` accepted during this call, which may include older bytes.
    @discardableResult
    mutating func submit(_ data: Data, send: Send) -> Int {
        guard !data.isEmpty else { return 0 }
        guard isEmpty else {
            append(data)
            return drain(send: send)
        }

        // Nothing is buffered, so offer the caller's bytes directly and keep
        // only what the consumer refused.
        let sent = data.withUnsafeBytes { raw -> Int in
            var offset = 0
            while offset < raw.count {
                let end = min(offset + chunkSize, raw.count)
                guard send(UnsafeRawBufferPointer(rebasing: raw[offset..<end])) else { break }
                offset = end
                failedAttempts = 0
            }
            return offset
        }
        if sent < data.count {
            failedAttempts += 1
            append(data.suffix(from: data.startIndex + sent))
        }
        return sent
    }

    /// Sends buffered bytes in order until the buffer is empty or `send`
    /// refuses a chunk. Returns the number of bytes accepted.
    @discardableResult
    mutating func drain(send: Send) -> Int {
        var sent = 0
        while !isEmpty {
            let length = min(chunkSize, count)
            let start = head
            let accepted = bytes.withUnsafeBytes { raw in
                send(UnsafeRawBufferPointer(rebasing: raw[start..<(start + length)]))
            }
            guard accepted else {
                failedAttempts += 1
                break
            }
            head += length
            sent += length
            failedAttempts = 0
        }
        if isEmpty {
            bytes.removeAll()
            head = 0
        } else {
            compactIfNeeded()
        }
        return sent
    }

    /// Returns the dropped byte total the first time bytes were dropped, and
    /// nil afterwards, so the caller logs the loss once.
    mutating func takeDropReport() -> Int? {
        guard droppedByteCount > 0, !hasReportedDrop else { return nil }
        hasReportedDrop = true
        return droppedByteCount
    }

    mutating func removeAll() {
        bytes.removeAll()
        head = 0
        failedAttempts = 0
    }

    private mutating func compactIfNeeded() {
        guard head > 0, head >= bytes.count / 2 else { return }
        bytes.removeSubrange(0..<head)
        head = 0
    }
}
