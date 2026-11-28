#if NTP_TEST_SEAMS
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The FFmpeg producer's asynchronous read between its admission and its blocking wait (the interval the adapter
/// adds), held with `FFmpegPacketProducer.admissionGate`: a second read is rejected before anything is dispatched;
/// the held read, once its lease is cancelled, ends with `CancellationError` without consuming and without disturbing
/// the reservation a replacement read made meanwhile; the replacement receives the retained packets in order.
@Suite(.serialized) struct FFmpegReadAdmissionTransitionTests {
    /// The test's gate: records that a read reached it, holds it until released; a cancelled read is released too.
    final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var reachedCount = 0, released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var reached: Int { lock.withLock { reachedCount } }
        func release() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                released = true; defer { waiters.removeAll() }; return waiters
            }
            for waiter in waiting { waiter.resume() }
        }
        func pass() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resume = lock.withLock { () -> Bool in
                        reachedCount += 1
                        if released { return true }
                        waiters.append(continuation); return false
                    }
                    if resume { continuation.resume() }
                }
            } onCancel: { self.release() }
        }
    }
    private func expected(_ url: URL) throws -> [FFmpegEncodedPacket.Snapshot] {
        let demux = try FFmpegDemuxContext(url: url)
        var result: [FFmpegEncodedPacket.Snapshot] = []
        while let packet = try demux.next() { result.append(packet.snapshot()) }
        return result
    }

    @Test(.timeLimit(.minutes(1))) func aHeldReadIsRejectedTwiceRetiredAloneAndTheReplacementReadsOn() async throws {
        let url = try #require(Bundle.module.url(forResource: "long-opus.webm", withExtension: nil, subdirectory: "Fixtures/PacketProducer"))
        let data = try Data(contentsOf: url), packets = try expected(url)
        let input = PlaybackGatedInput(data, open: 524_288, tailOpen: data.count - 262_144)
        let producer = try await FFmpegPacketProducer.open(input: input)
        let hold = Hold()
        defer { hold.release(); input.gate.open(.data); producer.stop() }
        let first = producer.makeReadLease(), other = producer.makeReadLease()
        #expect(await playbackEventually { input.gate.waitingReaders > 0 })
        var prefix = 0
        while producer.snapshot().unread > 0 {
            #expect(try #require(try await first.next()).snapshot() == packets[prefix]); prefix += 1
        }
        // The held read: admitted (the slot reserved), stopped before its blocking wait.
        let held = Task { () -> String in
            do { return try await FFmpegPacketProducer.$admissionGate.withValue({ await hold.pass() }) { try await first.next() } == nil ? "end" : "packet" }
            catch { return "\(error)" }
        }
        // Without this, nothing below is meaningful; stop at once (the deferred release retires the held work).
        try #require(await playbackEventually { hold.reached == 1 && producer.snapshot().waitingConsumer }, "the read was not held after its admission")
        // A second read, on the same lease and on another, is rejected at once.
        let concurrent = "\(NativePCMDecoder.Failure.concurrentRead)"
        do { _ = try await first.next(); Issue.record("a second read on the held lease was admitted") }
        catch { #expect("\(error)" == concurrent) }
        do { _ = try await other.next(); Issue.record("a read on another lease was admitted beside the held one") }
        catch { #expect("\(error)" == concurrent) }
        #expect(hold.reached == 1, "a rejected read reached the gate")
        // The held read's lease is retired; a replacement read reserves the slot and waits.
        first.cancel()
        #expect(await playbackEventually { !producer.snapshot().waitingConsumer })
        let replacement = Task { () -> FFmpegEncodedPacket.Snapshot? in try await other.next()?.snapshot() }
        #expect(await playbackEventually { producer.snapshot().waitingConsumer }, "the replacement read did not reserve the slot")
        // The stale read continues: it ends without consuming and leaves the replacement's reservation in place.
        hold.release()
        #expect(await held.value == "\(CancellationError())")
        #expect(producer.snapshot().waitingConsumer && producer.snapshot().readIndex == Int64(prefix),
            "the stale read consumed a packet or retired the replacement's reservation")
        // The replacement receives the next retained packet, then every later one in order.
        input.gate.open(.data)
        #expect(try await replacement.value == packets[prefix])
        var index = prefix + 1
        while let packet = try await other.next() {
            if index < packets.count { #expect(packet.snapshot() == packets[index], "packet \(index) differs") }
            index += 1
        }
        #expect(index == packets.count)
        // Nothing is left waiting, and a replacement lease reading from the start receives the whole retained sequence.
        #expect(!producer.snapshot().waitingConsumer)
        other.cancel()
        let again = producer.makeReadLease()
        #expect(try again.seekWithinBuffer(to: 0))
        var count = 0
        while let packet = try await again.next() {
            if count < packets.count { #expect(packet.snapshot() == packets[count]) }
            count += 1
        }
        #expect(count == packets.count && producer.snapshot().retained == packets.count)
    }
}
#endif
