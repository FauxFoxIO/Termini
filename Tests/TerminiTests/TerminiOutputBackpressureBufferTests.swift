import Foundation
import Testing
@testable import Termini

/// A consumer that records every chunk it accepts and refuses while `isFull`.
private final class FakeMailbox {
    var isFull = false
    var refusalsBeforeAccepting = 0
    private(set) var accepted: [UInt8] = []
    private(set) var calls = 0

    func send(_ raw: UnsafeRawBufferPointer) -> Bool {
        calls += 1
        if refusalsBeforeAccepting > 0 {
            refusalsBeforeAccepting -= 1
            return false
        }
        guard !isFull else { return false }
        accepted.append(contentsOf: raw)
        return true
    }
}

private func bytes(_ text: String) -> Data { Data(text.utf8) }

/// The output backpressure buffer and pump: arrival order, retries, the cap and its drop report.
@Suite struct TerminiOutputBackpressureBufferTests {
    @Test
    func submitSendsDirectlyWhenNothingIsBuffered() {
        var buffer = TerminiOutputBackpressureBuffer()
        let mailbox = FakeMailbox()

        let sent = buffer.submit(bytes("hello"), send: mailbox.send)

        #expect(sent == 5)
        #expect(buffer.isEmpty)
        #expect(mailbox.accepted == Array("hello".utf8))
    }

    @Test
    func refusedOutputIsKeptAndRetriedInFullWithoutLoss() {
        var buffer = TerminiOutputBackpressureBuffer()
        let mailbox = FakeMailbox()
        mailbox.isFull = true

        let refused = buffer.submit(bytes("abc"), send: mailbox.send)
        #expect(refused == 0)
        #expect(buffer.count == 3)
        #expect(mailbox.accepted.isEmpty)

        mailbox.isFull = false
        let drained = buffer.drain(send: mailbox.send)
        #expect(drained == 3)
        #expect(buffer.isEmpty)
        #expect(mailbox.accepted == Array("abc".utf8))
    }

    @Test
    func newOutputNeverPassesBufferedOutput() {
        var buffer = TerminiOutputBackpressureBuffer()
        let mailbox = FakeMailbox()
        mailbox.isFull = true
        buffer.submit(bytes("first "), send: mailbox.send)

        // Room appears, but "second" arrives while "first " is still buffered.
        mailbox.isFull = false
        let sent = buffer.submit(bytes("second "), send: mailbox.send)
        buffer.submit(bytes("third"), send: mailbox.send)

        #expect(sent == 13)
        #expect(buffer.isEmpty)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "first second third")
    }

    @Test
    func newOutputBehindABacklogIsBufferedWhileTheMailboxStaysFull() {
        var buffer = TerminiOutputBackpressureBuffer()
        let mailbox = FakeMailbox()
        mailbox.isFull = true
        buffer.submit(bytes("one "), send: mailbox.send)
        buffer.submit(bytes("two "), send: mailbox.send)
        buffer.submit(bytes("three"), send: mailbox.send)

        #expect(mailbox.accepted.isEmpty)
        #expect(buffer.count == 13)

        mailbox.isFull = false
        buffer.drain(send: mailbox.send)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "one two three")
    }

    @Test
    func drainStopsAtTheFirstRefusedChunkAndKeepsTheRest() {
        var buffer = TerminiOutputBackpressureBuffer(capacity: 1024, chunkSize: 4)
        let mailbox = FakeMailbox()
        mailbox.isFull = true
        buffer.submit(bytes("0123456789"), send: mailbox.send)
        #expect(buffer.count == 10)

        mailbox.isFull = false
        mailbox.refusalsBeforeAccepting = 0
        // Accept two chunks (8 bytes), then fill up.
        var accepts = 0
        let sent = buffer.drain { raw in
            guard accepts < 2 else { return false }
            accepts += 1
            return mailbox.send(raw)
        }

        #expect(sent == 8)
        #expect(buffer.count == 2)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "01234567")

        buffer.drain(send: mailbox.send)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "0123456789")
        #expect(buffer.isEmpty)
    }

    @Test
    func directSendKeepsOnlyTheChunksTheMailboxRefused() {
        var buffer = TerminiOutputBackpressureBuffer(capacity: 1024, chunkSize: 4)
        let mailbox = FakeMailbox()
        var accepts = 0

        let sent = buffer.submit(bytes("0123456789")) { raw in
            guard accepts < 1 else { return false }
            accepts += 1
            return mailbox.send(raw)
        }

        #expect(sent == 4)
        #expect(buffer.count == 6)
        buffer.drain(send: mailbox.send)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "0123456789")
    }

    @Test
    func overCapacityKeepsTheNewestBytesAndCountsTheLoss() {
        var buffer = TerminiOutputBackpressureBuffer(capacity: 8, chunkSize: 4)
        let mailbox = FakeMailbox()
        mailbox.isFull = true
        buffer.submit(bytes("AAAAAA"), send: mailbox.send)
        buffer.submit(bytes("BBBBBB"), send: mailbox.send)

        #expect(buffer.count == 8)
        #expect(buffer.droppedByteCount == 4)

        mailbox.isFull = false
        buffer.drain(send: mailbox.send)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "AABBBBBB")
    }

    @Test
    func oneWriteLargerThanCapacityKeepsItsTail() {
        var buffer = TerminiOutputBackpressureBuffer(capacity: 4, chunkSize: 4)
        let mailbox = FakeMailbox()
        mailbox.isFull = true
        buffer.submit(bytes("xy"), send: mailbox.send)
        buffer.submit(bytes("0123456789"), send: mailbox.send)

        #expect(buffer.count == 4)
        #expect(buffer.droppedByteCount == 8)

        mailbox.isFull = false
        buffer.drain(send: mailbox.send)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "6789")
    }

    @Test
    func appendBuffersWithoutSending() {
        var buffer = TerminiOutputBackpressureBuffer()
        buffer.append(bytes("early "))
        buffer.append(bytes("bytes"))
        #expect(buffer.count == 11)

        let mailbox = FakeMailbox()
        buffer.drain(send: mailbox.send)
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "early bytes")
    }

    @Test
    func dropIsReportedOnce() {
        var buffer = TerminiOutputBackpressureBuffer(capacity: 4, chunkSize: 4)
        #expect(buffer.takeDropReport() == nil)

        buffer.append(bytes("123456"))
        #expect(buffer.takeDropReport() == 2)

        buffer.append(bytes("789"))
        #expect(buffer.droppedByteCount == 5)
        #expect(buffer.takeDropReport() == nil)
    }

    @Test
    func retryDelayStartsAtTheNextTurnThenBacksOffAndResetsOnProgress() {
        var buffer = TerminiOutputBackpressureBuffer()
        let mailbox = FakeMailbox()
        mailbox.isFull = true
        buffer.submit(bytes("x"), send: mailbox.send)

        var delays: [TimeInterval] = [buffer.retryDelay]
        for _ in 0..<7 {
            buffer.drain(send: mailbox.send)
            delays.append(buffer.retryDelay)
        }

        #expect(delays.first == 0)
        #expect(delays == delays.sorted())
        #expect(delays.last == TerminiOutputBackpressureBuffer.retryDelays.last)
        #expect(delays.contains { $0 > 0 && $0 < 0.05 })

        mailbox.isFull = false
        buffer.drain(send: mailbox.send)
        #expect(buffer.retryDelay == 0)
    }

    @Test
    func removeAllEmptiesTheBuffer() {
        var buffer = TerminiOutputBackpressureBuffer()
        buffer.append(bytes("pending"))
        buffer.removeAll()
        #expect(buffer.isEmpty)
    }

    @Test
    @MainActor
    func pumpBuffersUntilReadyThenFlushesInOrder() {
        let mailbox = FakeMailbox()
        var ready = false
        var deliveries = 0
        let pump = TerminiOutputPump(
            isReady: { ready },
            send: mailbox.send,
            tick: {},
            didDeliver: { deliveries += 1 },
            log: { _ in }
        )

        pump.enqueue(bytes("a"))
        pump.enqueue(bytes("b"))
        #expect(mailbox.calls == 0)

        ready = true
        pump.enqueue(bytes("c"))
        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "abc")
        #expect(deliveries == 1)
    }

    @Test
    @MainActor
    func pumpRetriesAfterATickUntilTheBacklogIsDelivered() async {
        let mailbox = FakeMailbox()
        mailbox.isFull = true
        var ticks = 0
        let pump = TerminiOutputPump(
            isReady: { true },
            send: mailbox.send,
            tick: {
                ticks += 1
                // The tick drains the app mailbox, which frees room after a few turns.
                if ticks >= 3 { mailbox.isFull = false }
            },
            didDeliver: {},
            log: { _ in }
        )

        pump.enqueue(bytes("one "))
        pump.enqueue(bytes("two"))

        for _ in 0..<200 where String(decoding: mailbox.accepted, as: UTF8.self) != "one two" {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(String(decoding: mailbox.accepted, as: UTF8.self) == "one two")
        #expect(ticks >= 3)
    }
}
