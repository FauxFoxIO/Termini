//
//  TerminiOutputPump.swift
//  Termini
//

import Foundation

/// Feeds host-owned terminal output to a Ghostty surface from the main actor
/// without ever waiting on Ghostty's IO mailbox.
///
/// The IO thread pushes surface messages into the app's mailbox, and only
/// `ghostty_app_tick` drains it. That tick runs on the main thread, so a
/// blocking push into the IO mailbox from the main thread can wait forever for
/// an IO thread that waits for the tick. The pump offers output through the
/// non-blocking call; whatever the surface refuses stays in order in a bounded
/// buffer and is retried on a later main-actor turn after a tick.
@MainActor
final class TerminiOutputPump {
    private var buffer: TerminiOutputBackpressureBuffer
    private var retryScheduled = false

    /// True once the surface exists and has ticked, the only state in which
    /// output may be offered.
    private let isReady: @MainActor () -> Bool
    /// Offers one chunk to the surface; false when the surface refused it.
    private let send: TerminiOutputBackpressureBuffer.Send
    /// Drains the app mailbox, which frees the IO thread and so mailbox room.
    private let tick: @MainActor () -> Void
    /// Runs after bytes reached the surface (draw scheduling).
    private let didDeliver: @MainActor () -> Void
    private let log: @MainActor (String) -> Void

    init(
        buffer: TerminiOutputBackpressureBuffer = TerminiOutputBackpressureBuffer(),
        isReady: @escaping @MainActor () -> Bool,
        send: @escaping TerminiOutputBackpressureBuffer.Send,
        tick: @escaping @MainActor () -> Void,
        didDeliver: @escaping @MainActor () -> Void,
        log: @escaping @MainActor (String) -> Void
    ) {
        self.buffer = buffer
        self.isReady = isReady
        self.send = send
        self.tick = tick
        self.didDeliver = didDeliver
        self.log = log
    }

    /// Delivers `data` behind any buffered output, or buffers it until the
    /// surface is ready.
    func enqueue(_ data: Data) {
        guard !data.isEmpty else { return }
        guard isReady() else {
            buffer.append(data)
            reportDropIfNeeded()
            return
        }
        let delivered = buffer.submit(data, send: send)
        finish(delivered: delivered)
    }

    /// Delivers buffered output once the surface has become ready.
    func flush() {
        guard isReady(), !buffer.isEmpty else { return }
        finish(delivered: buffer.drain(send: send))
    }

    private func finish(delivered: Int) {
        reportDropIfNeeded()
        if delivered > 0 { didDeliver() }
        scheduleRetryIfNeeded()
    }

    private func scheduleRetryIfNeeded() {
        guard !buffer.isEmpty, !retryScheduled else { return }
        retryScheduled = true
        let delay = buffer.retryDelay
        if delay <= 0 {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.retry() }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.retry() }
            }
        }
    }

    private func retry() {
        retryScheduled = false
        guard isReady(), !buffer.isEmpty else { return }
        tick()
        finish(delivered: buffer.drain(send: send))
    }

    private func reportDropIfNeeded() {
        guard let dropped = buffer.takeDropReport() else { return }
        log(
            "terminal output backlog exceeded \(buffer.capacity) bytes; "
                + "dropped the oldest \(dropped) bytes"
        )
    }
}
