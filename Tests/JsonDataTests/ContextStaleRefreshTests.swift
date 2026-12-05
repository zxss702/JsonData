import Foundation
import XCTest
@testable import JsonDataCore

// Regression suite for cross-context cache invalidation + caller-side on-demand
// refresh added to ModelContext (`stale` markers stamped by a sibling `save`, and
// bare `model(for:)` re-hydrating a cached live instance only when it is stale).
//
// The mechanism is exercised with two contexts that share the same store:
//   writer — a temporary `ModelContext(container)` (stands in for DatabaseActor)
//   reader — `container.mainContext`, read through the bare `model(for:)` path
// Before the fix the reader's bare read returned the stale cached value forever;
// after the fix it observes the writer's committed changes while still honouring
// its own local pending edits, keeping the live object identity.
final class ContextStaleRefreshTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextStaleRefresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // (R1/R2) A sibling commit becomes visible through a bare `model(for:)` read.
    func testSiblingSaveIsVisibleToBareRead() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(
            for: StaleRow.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite")))
        let reader = container.mainContext
        let writer = ModelContext(container)
        reader.autosaveEnabled = false
        writer.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        writer.insert(row)
        try writer.save()

        // Prime the reader cache (miss path -> fresh load, false).
        guard let cached = reader.model(for: row.persistentModelID) as? StaleRow else {
            return XCTFail("reader could not load the row")
        }
        XCTAssertFalse(cached.isPaused)

        // Writer flips the flag and commits.
        row.isPaused = true
        try writer.save()

        // Reader's bare read must now observe the new value in the SAME instance.
        let reread = reader.model(for: row.persistentModelID) as? StaleRow
        XCTAssertTrue(reread?.isPaused == true, "R1: sibling save not visible to bare read")
        XCTAssertTrue(reread === cached, "R5: refresh must preserve the cached instance identity")

        // R2: flip back; the second commit propagates too.
        row.isPaused = false
        try writer.save()
        let back = reader.model(for: row.persistentModelID) as? StaleRow
        XCTAssertTrue(back?.isPaused == false, "R2: restore not visible to bare read")
        XCTAssertTrue(back === cached)
    }

    // (R6) A refresh updates fields without marking the reader dirty, while the
    // array column is also replaced, so the same latent bug as isPaused is fixed.
    func testRefreshDoesNotDirtyReaderButReplacesArrayColumn() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(
            for: StaleRow.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite")))
        let reader = container.mainContext
        let writer = ModelContext(container)
        reader.autosaveEnabled = false
        writer.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        writer.insert(row)
        try writer.save()
        _ = reader.model(for: row.persistentModelID) as? StaleRow
        XCTAssertFalse(reader.hasChanges)

        // Writer appends to the array and bumps a scalar, then commits.
        row.notes.append("evt")
        row.count = 7
        try writer.save()

        let reread = reader.model(for: row.persistentModelID) as? StaleRow
        XCTAssertEqual(reread?.notes, ["evt"], "R: array column must refresh too")
        XCTAssertEqual(reread?.count, 7)
        XCTAssertFalse(reader.hasChanges, "R6: refresh must not register a local change")
    }

    // (R3) A local pending edit on the reader wins over a sibling commit until the
    // reader becomes clean again, then it converges to the newest committed value.
    func testReaderPendingEditIsNotClobberedThenConverges() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(
            for: StaleRow.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite")))
        let reader = container.mainContext
        let writer = ModelContext(container)
        reader.autosaveEnabled = false
        writer.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        writer.insert(row)
        try writer.save()
        guard let live = reader.model(for: row.persistentModelID) as? StaleRow else {
            return XCTFail("reader could not load")
        }

        // Sibling commits true; reader marks the row dirty (count) before reading,
        // so it is pending and must keep its own state rather than be overwritten.
        row.isPaused = true
        try writer.save()
        live.count = 42          // makes the reader's copy pending (autosave off)
        XCTAssertTrue(reader.hasChanges)

        let reread = reader.model(for: row.persistentModelID) as? StaleRow
        XCTAssertEqual(reread?.count, 42, "R3: local pending edit must survive refresh")
        // The stale marker is retained (not cleared while pending), so after the
        // reader commits it will still converge on the next sibling save.

        // Reader commits its own edit, then the writer commits a further change.
        try reader.save()
        XCTAssertFalse(reader.hasChanges)
        row.count = 99
        try writer.save()
        let converged = reader.model(for: row.persistentModelID) as? StaleRow
        XCTAssertEqual(converged?.count, 99, "R3: after becoming clean the reader converges")
    }

    // (R4) Writer insert/delete is visible to the reader's standard reads: insert via
    // a bare `model(for:)` (miss -> load), delete via `fetch` (fresh DB read).
    // Propagating a sibling DELETE into an already-cached live instance is intentionally
    // out of scope for this pause fix and is NOT asserted here.
    func testInsertAndDeleteCrossContext() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(
            for: StaleRow.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite")))
        let reader = container.mainContext
        let writer = ModelContext(container)
        reader.autosaveEnabled = false
        writer.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        writer.insert(row)
        try writer.save()

        // Visible via fetch (fresh DB read) and via bare model(for:) (miss -> load).
        XCTAssertEqual(try reader.fetch(FetchDescriptor<StaleRow>()).count, 1, "R4 insert")
        XCTAssertTrue(reader.model(for: row.persistentModelID) is StaleRow)

        writer.delete(row)
        try writer.save()
        XCTAssertEqual(try reader.fetch(FetchDescriptor<StaleRow>()).count, 0, "R4 delete")
    }

    // (R8, partial) Successive sibling commits each converge to the newest value and a
    // repeated read is stable — no lost update across sequential saves. The stricter
    // "generation bumped mid-read" case (clear marker only when gen still matches) is a
    // code-path guarantee exercised by `testConcurrentSaveAndReadNoDeadlock`, not asserted
    // deterministically here.
    func testRepeatedCommitsConvergeWithoutLoss() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(
            for: StaleRow.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite")))
        let reader = container.mainContext
        let writer = ModelContext(container)
        reader.autosaveEnabled = false
        writer.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        writer.insert(row)
        try writer.save()
        _ = reader.model(for: row.persistentModelID) as? StaleRow

        for i in 1...5 {
            row.count = i
            try writer.save()
            // Read twice: the first consumes the marker, the second must be stable.
            XCTAssertEqual((reader.model(for: row.persistentModelID) as? StaleRow)?.count, i)
            XCTAssertEqual((reader.model(for: row.persistentModelID) as? StaleRow)?.count, i)
        }
    }

    // (R7) A context bound to a DIFFERENT store is never invalidated by our saves.
    func testDifferentStoreIsNotInvalidated() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = directory.appendingPathComponent("a.sqlite")
        let urlB = directory.appendingPathComponent("b.sqlite")
        let containerA = try ModelContainer(for: StaleRow.self, configurations: ModelConfiguration(url: urlA))
        let readerA = containerA.mainContext
        let writerA = ModelContext(containerA)
        readerA.autosaveEnabled = false
        writerA.autosaveEnabled = false

        let containerB = try ModelContainer(for: StaleRow.self, configurations: ModelConfiguration(url: urlB))
        let readerB = containerB.mainContext
        readerB.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        writerA.insert(row)
        try writerA.save()
        _ = readerA.model(for: row.persistentModelID) as? StaleRow

        row.isPaused = true
        try writerA.save()
        // Store A's reader reflects it; store B is a separate file with no such row.
        XCTAssertTrue((readerA.model(for: row.persistentModelID) as? StaleRow)?.isPaused == true)
        XCTAssertEqual(try readerB.fetch(FetchDescriptor<StaleRow>()).count, 0, "R7 isolation")
    }

    // (R9/R12) Concurrent sibling saves interleaved with bare reads must not deadlock
    // and must not raise a Mutex reentrancy fatal. Only `Sendable` values are captured
    // (the container and a `PersistentIdentifier`); the final committed value is written
    // explicitly (true) by the last save, so after the threads join a fresh read must
    // converge to it — deterministic, not timing-sensitive.
    func testConcurrentSaveAndReadNoDeadlock() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(
            for: StaleRow.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite")))
        container.mainContext.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        let primer = ModelContext(container)
        primer.autosaveEnabled = false
        primer.insert(row)
        try primer.save()
        let pid = row.persistentModelID
        // Prime the shared main context cache so later saves stamp it dirty.
        _ = container.mainContext.model(for: pid) as? StaleRow

        let iterations = 40
        let group = DispatchGroup()
        let start = DispatchSemaphore(value: 0)

        group.enter()
        DispatchQueue.global().async {
            start.wait()
            for i in 0..<iterations {
                let writer = ModelContext(container)
                writer.autosaveEnabled = false
                if let live = writer.model(for: pid) as? StaleRow {
                    // Alternate, then force a known final value on the last commit.
                    live.isPaused = (i == iterations - 1) ? true : !live.isPaused
                    try? writer.save()
                }
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global().async {
            start.wait()
            for _ in 0..<(iterations * 2) {
                _ = container.mainContext.model(for: pid) as? StaleRow
            }
            group.leave()
        }

        start.signal()
        start.signal()
        let finished = group.wait(timeout: .now() + 30)
        XCTAssertEqual(finished, .success, "R9/R12: interleaved save x read did not finish (deadlock?)")

        // Deterministic: the last save committed true, so the main context must converge.
        let final = container.mainContext.model(for: pid) as? StaleRow
        XCTAssertTrue(final?.isPaused == true, "R12: bare read must converge to the last committed value")
    }

    // (R10) A bare-read refresh coexists with a live @Query observation on the same
    // context: the observation keeps delivering and a committed change is reflected
    // through the bare read (deterministic assertion on the same instance). NOTE: this
    // does not deterministically drive the precise R13 race (an older, not-yet-delivered
    // snapshot being dropped by the merge's `revision < known.revision` guard) — that is
    // a code-path guarantee from writing `observedModelRevisions[id]=r` during refresh,
    // not a scenario asserted here.
    @MainActor
    func testObservationAndBareReadCoexist() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(
            for: StaleRow.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite")))
        let reader = container.mainContext
        reader.autosaveEnabled = false

        let row = StaleRow(isPaused: false)
        do { let w = ModelContext(container); w.autosaveEnabled = false; w.insert(row); try w.save() }

        let deliveries = Protected(0)
        let expectFirst = expectation(description: "first observation")
        let cancellable = reader.startObservation(FetchDescriptor<StaleRow>()) { _ in
            let n = deliveries.withValue { v -> Int in v += 1; return v }
            if n == 1 { expectFirst.fulfill() }
        }
        defer { cancellable.cancel() }

        await fulfillment(of: [expectFirst], timeout: 5)

        // Sibling flips the flag; bare read must reflect true and stay true across
        // any subsequent observation delivery (no regression).
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        if let cached = writer.model(for: row.persistentModelID) as? StaleRow {
            cached.isPaused = true
            try writer.save()
        }
        XCTAssertEqual((reader.model(for: row.persistentModelID) as? StaleRow)?.isPaused, true, "R10: bare read converges")

        // Let any observation callback settle, then confirm the flag never reverted.
        try await Task.sleep(for: .seconds(0.3))
        XCTAssertEqual((reader.model(for: row.persistentModelID) as? StaleRow)?.isPaused, true, "R10: stable after observation settles")
    }
}

private final class Protected<V>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: V
    init(_ value: V) { self.value = value }
    func withValue<R>(_ body: (inout V) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

@Model
private final class StaleRow {
    var isPaused: Bool
    var count: Int
    var notes: [String]

    // Required arg so construction never resolves to the macro's no-arg `init()`
    // (which leaves fields unset and violates the NOT NULL column). Tests build with
    // `StaleRow(isPaused: false)`; the macro `init()` remains only for fault decode.
    init(isPaused: Bool, count: Int = 0, notes: [String] = []) {
        self.isPaused = isPaused
        self.count = count
        self.notes = notes
    }
}
