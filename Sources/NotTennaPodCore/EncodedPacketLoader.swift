import Foundation

/// The one encoded-packet loading lifecycle every packet producer shares (`NativeAudioPacketProducer` for WAV,
/// ADTS, FLAC and MP4, `NativeMP3PacketProducer`, `FFmpegPacketProducer`): the condition, the retained queue
/// (`EncodedAudioQueue`), Media3's load control, read admission, source-retry and failure observation, failure,
/// exit and buffer-state publication. Each format keeps its own parse loop and calls `Loading`'s primitives; the
/// loader has no loop and no format hook of its own.
///
/// Ownership: the public producer owns the loader and its format state, and its `deinit` stops the loader (the only
/// stop edge besides an explicit `stop()`). The running operation receives the format state and a `Loading` handle,
/// never the producer; observers hold the loader weakly; leases hold the loader, never the producer. So dropping
/// the producer stops a load whatever it is blocked on.
final class EncodedPacketLoader<Packet: Sendable>: @unchecked Sendable {
    struct Snapshot: Sendable {
        let unread, retained: Int
        let firstIndex, readIndex, writeIndex, startTimeMicroseconds: Int64
        let allocatedBytes, encodedBytes: Int64
        /// The queued packets' first and largest timestamps.
        let queuedRange: ClosedRange<Int64>?
        let largestQueuedMicroseconds: Int64?
        /// The last range admitted while the load was usable; kept through stop and failure.
        let admittedRange: ClosedRange<Int64>?
        let positionMicroseconds: Int64
        let speed: Float
        let reading, waitingForBudget, waitingConsumer, ended, cancelled, exited: Bool
    }
    /// A read's claim on the producer's one reader slot. Unique per admission; it names its lease.
    struct ReadToken: Sendable, Equatable {
        fileprivate let lease: UInt64?
        fileprivate let serial: UInt64
    }
    enum Admission<Delivery> {
        /// Served at once: a packet's delivery, or nil at the end of the period.
        case served(Delivery?)
        /// Nothing to serve: the slot is reserved for this read, to be continued by `wait`.
        case reserved(ReadToken)
    }
    /// What one `enqueue` reports beside its packets.
    struct EnqueueReport {
        /// The stream (or the edit) ended with these packets.
        var ended = false
        /// The format's identity of the furthest packet admitted, for the retry's progress.
        var extractedThrough: Int64?
        /// Whether these packets count as retry progress (FFmpeg packets without a byte identity do not).
        var recordsProgress = true
        /// The input position reached, for Media3's load decision after each 1 MiB of input.
        var inputPosition: Int64?
        /// Ask for a load decision now, whatever the input position.
        var forceLoadCheck = false
    }
    /// The published playback facts a format may set while it prepares.
    struct Facts {
        var positionMicroseconds: Int64
        var durationMicroseconds: Int64?
        var sourceSeekable: Bool?
    }

    let bufferState: PCMBufferState
    let sourceFailure = PCMSourceFailure()
    let retry: PCMSourceRetry?
    let targetBytes: Int64
    private let estimatesDurationAtEnd: Bool
    private let condition = NSCondition()
    private var input: (any MediaByteInput)?
    private var queue = EncodedAudioQueue<Packet>()
    private var facts: Facts
    private var speed: Float = 1
    private var checkBudget = true, waitingForBudget = false, reading = false
    private var ended = false, cancelled = false, exited = false
    private var error: (any Error)?
    private var reader: ReadToken?
    private var serials: UInt64 = 0
    private var liveLeases: Set<UInt64> = []
    private var loadCheckOrigin: Int64 = 0
    private var admittedRange: ClosedRange<Int64>?
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private var failureObserver: Task<Void, Never>?, retryObserver: Task<Void, Never>?

    init(input: (any MediaByteInput)?, targetBytes: Int64, positionMicroseconds: Int64 = 0, durationMicroseconds: Int64?,
         sourceSeekable: Bool?, estimatesDurationAtEnd: Bool) {
        self.input = input; self.targetBytes = targetBytes; self.estimatesDurationAtEnd = estimatesDurationAtEnd
        retry = input?.sourceRetry
        bufferState = PCMBufferState(sourceRetry: input?.sourceRetry)
        facts = Facts(positionMicroseconds: positionMicroseconds, durationMicroseconds: durationMicroseconds, sourceSeekable: sourceSeekable)
    }
    /// A period beyond its known end: nothing to load, ended and exited from the start.
    init(completedWithDuration duration: Int64, sourceSeekable: Bool?, retry: PCMSourceRetry?) {
        self.retry = retry; targetBytes = PlaybackLoadControl.audioTargetBytes; estimatesDurationAtEnd = false
        bufferState = PCMBufferState(sourceRetry: retry)
        facts = Facts(positionMicroseconds: 0, durationMicroseconds: duration, sourceSeekable: sourceSeekable)
        ended = true; exited = true
        publish()
    }

    /// Starts the observers, then runs the format's parse loop on its own queue. `operation` receives the format
    /// state and the loader's handle; it must not capture the producer (pass a static function or a closure over its
    /// arguments only). A throw fails the load (unless it was stopped); either way the load then exits.
    func start<State: AnyObject & Sendable>(label: String, state: State,
                                            _ operation: @escaping @Sendable (State, Loading) throws -> Void) {
        if let retry {
            let events = retry.events()
            retryObserver = Task { [weak self] in
                for await _ in events {
                    guard !Task.isCancelled else { return }
                    self?.retryChanged()
                }
            }
        }
        if let failure = input?.sourceFailure {
            let events = failure.events()
            failureObserver = Task { [weak self] in
                for await error in events {
                    guard !Task.isCancelled else { return }
                    self?.fail(error)
                }
            }
        }
        DispatchQueue(label: label).async { [self] in
            do { try operation(state, Loading(loader: self)) } catch { fail(error) }
            condition.lock()
            exited = true; waitingForBudget = false; reading = false; input = nil
            let waiters = exitWaiters; exitWaiters.removeAll()
            // A configuration wait ends with the load, prepared or not.
            condition.broadcast(); condition.unlock()
            for waiter in waiters { waiter.resume() }
        }
    }

    // MARK: The loader's side (the format's parse loop, on the loader's queue)

    /// The running parse loop's handle on its loader.
    struct Loading: @unchecked Sendable {
        fileprivate let loader: EncodedPacketLoader
        /// The input the load reads (nil once stopped and exited).
        var input: (any MediaByteInput)? { loader.condition.withLock { loader.input } }
        var retry: PCMSourceRetry? { loader.retry }
        /// Media3's load control, before each read: true to read on; false once the load is stopped or failed.
        func awaitBudget() throws -> Bool { try loader.awaitBudget() }
        /// Marks a blocking input read in progress (the snapshot's `reading`).
        func setReading(_ value: Bool) { loader.condition.withLock { loader.reading = value } }
        /// Format state readers read, changed under the loader's lock; then published and woken.
        func update<R>(_ body: (inout Facts) throws -> R) rethrows -> R { try loader.update(body) }
        /// Format state readers read, read or changed under the loader's lock, without publication.
        func locked<R>(_ body: () throws -> R) rethrows -> R {
            loader.condition.lock(); defer { loader.condition.unlock() }
            return try body()
        }
        /// Whether the load was stopped or failed.
        var isStopped: Bool { loader.condition.withLock { loader.cancelled || loader.error != nil } }
        /// Whether the load is stopped, failed or has its error committed (it then admits nothing).
        var refusesPackets: Bool { loader.condition.withLock { loader.cancelled || loader.error != nil || loader.retry?.committedError != nil } }
        /// Where Media3's 1 MiB load-decision interval starts counting.
        func setLoadCheckOrigin(_ position: Int64) { loader.condition.withLock { loader.loadCheckOrigin = position } }
        /// Admits packets, unless the load is stopped, failed or has its error committed (then nothing runs and the
        /// result is false: the parse loop stops). `body` runs under the loader's lock and appends with `append`.
        func enqueue(_ body: (_ append: (Packet, Int, Int64, Bool) throws -> Void, _ report: inout EnqueueReport) throws -> Void) throws -> Bool {
            try loader.enqueue(body)
        }
    }

    private func awaitBudget() throws -> Bool {
        condition.lock()
        while checkBudget && !cancelled && error == nil {
            do {
                if try queue.shouldContinueLoadingPreparedAudio(at: facts.positionMicroseconds, speed: speed, targetBytes: targetBytes) {
                    checkBudget = false; waitingForBudget = false; publish(); break
                }
            } catch { condition.unlock(); throw error }
            // The half-second safeguard measures from the heard position, but decoded audio not yet heard (decoder,
            // speed processing and output packet assembly) can itself exceed half a second: large output packets, low
            // sample rates, high speed, or silence being skipped. A reader that has read every loaded packet and waits
            // can only advance with more input, so waiting for playback progress would stall it for good. Load on
            // demand, one read of the format's unit per waiting read; the budget still decides every other load.
            if reader != nil && queue.unreadCount == 0 { waitingForBudget = false; publish(); break }
            waitingForBudget = true; publish(); condition.wait(); waitingForBudget = false
        }
        let usable = !cancelled && error == nil
        condition.unlock()
        return usable
    }

    private func update<R>(_ body: (inout Facts) throws -> R) rethrows -> R {
        condition.lock(); defer { condition.unlock() }
        let result = try body(&facts)
        publish(); condition.broadcast()
        return result
    }

    private func enqueue(_ body: (_ append: (Packet, Int, Int64, Bool) throws -> Void, _ report: inout EnqueueReport) throws -> Void) throws -> Bool {
        condition.lock()
        // A chosen source error is delivered after the drain: nothing more is admitted to the period it ends.
        guard !cancelled && error == nil && retry?.committedError == nil else { condition.unlock(); return false }
        var report = EnqueueReport(), added = 0
        do {
            try body({ packet, bytes, timestamp, keyframe in
                try self.queue.append(packet, encodedByteCount: bytes, timestampMicroseconds: timestamp, isKeyframe: keyframe)
                added += 1
            }, &report)
        } catch { condition.unlock(); throw error }
        if report.recordsProgress {
            retry?.recordSamples(added, durationKnown: facts.durationMicroseconds != nil, extractedThrough: report.extractedThrough)
        }
        if report.ended {
            ended = true
            if facts.durationMicroseconds == nil, estimatesDurationAtEnd {
                // ProgressiveMediaPeriod.onLoadCompleted: unknown duration is resolved only at the end of the stream,
                // with the original 10 ms final-sample estimate. It does not make a source seekable.
                facts.durationMicroseconds = queue.largestQueuedTimestampMicroseconds.map { Int64(clamping: Int128($0) + 10_000) } ?? 0
            }
        }
        // Media3 requests another load decision after more than 1 MiB of extractor input.
        if report.forceLoadCheck { checkBudget = true }
        else if let position = report.inputPosition, Int128(position) > Int128(loadCheckOrigin) + 1_048_576 {
            loadCheckOrigin = position; checkBudget = true
        }
        publish(); condition.broadcast(); condition.unlock()
        return true
    }

    // MARK: The readers' side

    final class Lease: @unchecked Sendable {
        fileprivate let loader: EncodedPacketLoader
        fileprivate let id: UInt64
        fileprivate init(loader: EncodedPacketLoader, id: UInt64) { self.loader = loader; self.id = id }
        deinit { cancel() }
        /// Retires this lease: its waiting read ends with `CancellationError`, its reservation (only its own) is
        /// released, and the producer stops counting it as a live reader.
        func cancel() { loader.cancelLease(id) }
    }

    func makeLease() -> Lease {
        condition.lock(); defer { condition.unlock() }
        serials &+= 1
        liveLeases.insert(serials)
        return Lease(loader: self, id: serials)
    }

    private func cancelLease(_ id: UInt64) {
        condition.lock(); defer { condition.unlock() }
        guard liveLeases.remove(id) != nil else { return }
        if reader?.lease == id { reader = nil; publish() }
        condition.broadcast()
    }

    /// Lock held: stops a read of `lease` that is no longer allowed to read.
    private func validate(_ lease: Lease?) throws {
        if let lease, !liveLeases.contains(lease.id) { throw CancellationError() }
        if let error { throw error }
        if cancelled { throw CancellationError() }
    }

    /// The configuration wait: until the format reports itself prepared (`prepared` returns its value, read under the
    /// loader's lock), the load ends or exits without it, fails or stops, or the input waits with the source's
    /// outstanding error (Media3's `maybeThrowPrepareError`, `PCMSourceRetry.unownedError`).
    func awaitPrepared<T>(_ lease: Lease?, _ prepared: () -> T?) throws -> T? {
        condition.lock(); defer { condition.unlock() }
        while prepared() == nil && error == nil && !cancelled && lease.map({ liveLeases.contains($0.id) }) != false && !ended && !exited {
            if let failure = outstandingError() { throw failure }
            condition.wait()
        }
        try validate(lease)
        return prepared()
    }

    /// Lock held: the source's error a waiting reader or preparation gets, while the input waits for bytes.
    private func outstandingError() -> (any Error)? {
        guard let failure = retry?.unownedError, input?.isWaitingForData == true else { return nil }
        return failure
    }

    /// Lock held: serves the next queued packet through the format's delivery, which may take the rest of its batch.
    private func serve<Delivery>(_ deliver: (Packet, () -> Packet?) throws -> Delivery) throws -> Delivery? {
        guard let first = queue.next()?.packet else { return nil }
        let delivery = try deliver(first) { self.queue.next()?.packet }
        // A seek can consume the retained prefix before a renderer exists. Recheck the same source policy when that
        // consumption frees bytes; never use decoder progress as the playback position.
        if waitingForBudget { checkBudget = true; condition.broadcast() }
        return delivery
    }

    /// Lock held: the end of the period without a packet, or the outstanding error, for a reader with nothing to read.
    /// A deferred restart or a committed error ends the decoder period, so its codec and processors can flush their
    /// tails (the presentation owner tells this apart from the end of the stream). With no presentation owning the
    /// retry, a replacement decoder that has consumed what is cached gets the outstanding network error.
    private func endOrError() throws -> Bool {
        if ended { return true }
        if let retry {
            if retry.requiresDeferredRestart || retry.committedError != nil { return true }
            if let failure = outstandingError() { throw failure }
        }
        return false
    }

    /// Admits a read in one critical section: a queued packet, the end of the period or an error is returned at once;
    /// otherwise the one reader slot is reserved for this read before the lock is released, and `wait` continues that
    /// reservation. A second admission while a read holds the slot is `concurrentRead`, at once.
    func admit<Delivery>(_ lease: Lease?, _ deliver: (Packet, () -> Packet?) throws -> Delivery) throws -> Admission<Delivery> {
        condition.lock(); defer { condition.unlock() }
        try validate(lease)
        guard reader == nil else { throw NativePCMDecoder.Failure.concurrentRead }
        if let delivery = try serve(deliver) { return .served(delivery) }
        if try endOrError() { return .served(nil) }
        serials &+= 1
        let token = ReadToken(lease: lease?.id, serial: serials)
        reader = token
        // A starving reader can release a loader held by the budget.
        publish(); condition.broadcast()
        return .reserved(token)
    }

    /// Continues a reservation until it is served, ends, fails or is retired; re-applies `admit`'s rules on every wake
    /// and never registers anew. A retired reservation (its lease cancelled, or replaced) ends with
    /// `CancellationError` without consuming anything.
    func wait<Delivery>(_ token: ReadToken, _ lease: Lease?, _ deliver: (Packet, () -> Packet?) throws -> Delivery) throws -> Delivery? {
        condition.lock(); defer { condition.unlock() }
        while true {
            guard reader == token else { throw CancellationError() }
            do {
                try validate(lease)
                if let delivery = try serve(deliver) { reader = nil; publish(); return delivery }
                if try endOrError() { reader = nil; publish(); return nil }
            } catch { reader = nil; publish(); throw error }
            condition.wait()
        }
    }

    /// A blocking read on a dedicated executor: `admit`, then `wait` inline when reserved.
    func next<Delivery>(_ lease: Lease?, _ deliver: (Packet, () -> Packet?) throws -> Delivery) throws -> Delivery? {
        switch try admit(lease, deliver) {
        case .served(let delivery): return delivery
        case .reserved(let token): return try wait(token, lease, deliver)
        }
    }

    /// Repositions the read cursor inside the retained queue: admitted only with no other live lease and no waiting
    /// read, never after stop or failure. Without `dependency` the queue's previous-keyframe selection decides;
    /// with it, the cursor backs up by the selected packet's dependency distance (nil refuses: that history is not
    /// retained, so the source must start a new load). Throws for a cancelled lease, a failure, a stopped load or a
    /// waiting read; returns false when the target is not inside what is retained.
    func seek(to target: Int64, by lease: Lease?, dependency: ((Packet) -> Int64?)?) throws -> Bool {
        condition.lock(); defer { condition.unlock() }
        try validate(lease)
        guard reader == nil else { throw NativePCMDecoder.Failure.concurrentRead }
        guard liveLeases.subtracting(lease.map { [$0.id] } ?? []).isEmpty else { return false }
        guard queue.seek(to: target, allowTimeBeyondBuffer: ended) else { return false }
        if let dependency {
            guard let selected = queue.nextSample?.packet, let distance = dependency(selected) else { return false }
            let start = queue.readIndex - distance
            guard start >= queue.firstIndex, queue.seek(toSampleIndex: start) else { return false }
        }
        facts.positionMicroseconds = target; checkBudget = true
        publish(); condition.broadcast()
        return true
    }

    /// The heard position and speed: retain the back buffer behind it and recheck the load.
    func updatePlayback(positionMicroseconds: Int64, speed: Float, by lease: Lease? = nil) throws {
        condition.lock(); defer { condition.unlock() }
        try validate(lease)
        facts.positionMicroseconds = positionMicroseconds; self.speed = speed
        queue.retainBackBuffer(at: positionMicroseconds)
        checkBudget = true
        publish(); condition.broadcast()
    }

    /// Validates the input synchronously before an already queued packet is exposed: forwarding an asynchronous
    /// failure can be scheduled after the reader. `source` is the input as the caller keeps it, so a failure still
    /// surfaces after the load has exited and released its own reference.
    func checkFailure(_ lease: Lease?, source: (any MediaByteInput)? = nil) throws {
        let input = source ?? condition.withLock { self.input }
        do { try input?.checkFailure() } catch { fail(error) }
        condition.lock(); defer { condition.unlock() }
        try validate(lease)
    }

    func snapshot<T>(_ make: (Snapshot) -> T) -> T {
        condition.lock(); defer { condition.unlock() }
        let queued = queue.firstQueuedTimestampMicroseconds.flatMap { first in queue.largestQueuedTimestampMicroseconds.map { first...$0 } }
        return make(Snapshot(unread: queue.unreadCount, retained: queue.retainedCount,
            firstIndex: queue.firstIndex, readIndex: queue.readIndex, writeIndex: queue.writeIndex,
            startTimeMicroseconds: queue.startTimeMicroseconds, allocatedBytes: queue.allocatedBytes,
            encodedBytes: queue.totalBytesWritten, queuedRange: queued,
            largestQueuedMicroseconds: queue.largestQueuedTimestampMicroseconds, admittedRange: admittedRange,
            positionMicroseconds: facts.positionMicroseconds, speed: speed, reading: reading,
            waitingForBudget: waitingForBudget, waitingConsumer: reader != nil,
            ended: ended, cancelled: cancelled, exited: exited))
    }

    func stop() {
        condition.lock()
        guard !cancelled else { condition.unlock(); return }
        cancelled = true; queue.reset(); bufferState.finish()
        let input = input, observers = (failureObserver, retryObserver)
        failureObserver = nil; retryObserver = nil
        condition.broadcast(); condition.unlock()
        input?.cancel(); observers.0?.cancel(); observers.1?.cancel(); sourceFailure.finish()
    }

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if exited { condition.unlock(); continuation.resume() }
            else { exitWaiters.append(continuation); condition.unlock() }
        }
    }

    private func fail(_ failure: any Error) {
        condition.lock()
        guard error == nil && !cancelled else { condition.unlock(); return }
        // A chosen source error is being delivered after codec and processor drainage. Later loader cleanup must not
        // erase that remaining PCM, nor replace the error the presentation reports.
        if retry?.committedError != nil { condition.broadcast(); condition.unlock(); return }
        error = failure; queue.reset(); bufferState.finish()
        let input = input
        condition.broadcast(); condition.unlock()
        input?.cancel(); retryObserver?.cancel(); sourceFailure.fail(failure)
    }

    private func retryChanged() {
        condition.lock(); defer { condition.unlock() }
        guard !cancelled && error == nil else { return }
        // A waiting reader re-evaluates the end of its period and the outstanding error.
        publish(); bufferState.notifySourceRetryChange(); condition.broadcast()
    }

    /// Lock held, so loading and reading publish in order. Notifications are bounded and run no observer code here.
    private func publish() {
        if !cancelled, error == nil {
            admittedRange = queue.firstQueuedTimestampMicroseconds.flatMap { first in queue.largestQueuedTimestampMicroseconds.map { first...$0 } }
        }
        bufferState.update(.init(bufferedThroughMicroseconds: queue.largestQueuedTimestampMicroseconds,
            allocatedBytes: queue.allocatedBytes, targetBytes: targetBytes,
            isLoading: !waitingForBudget && !ended, isFinalBuffered: ended,
            isWaitingForSamples: reader != nil,
            isWaitingForSource: reader != nil && input?.isWaitingForData == true,
            isUsable: !cancelled && error == nil, durationMicroseconds: facts.durationMicroseconds,
            sourceSeekable: facts.sourceSeekable))
    }
}
