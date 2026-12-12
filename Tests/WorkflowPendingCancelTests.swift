import Core
import Foundation
import Services
import Testing
@testable import Genre_Updater

@Suite("Workflow pending cancellation")
@MainActor
struct WorkflowPendingCancelTests {
    @Test("successful preflight entries stay visible after live batch cancellation")
    func successfulPreflightEntriesStayVisibleAfterLiveBatchCancellation() async throws {
        let run = makeRandomAccessLiveBatchRun(cancellingWriteTrackIDs: ["as-batch-year"])
        let viewModel = run.viewModel

        startRandomAccessLiveYearBatch(run)

        try await waitForWorkflowToReturnToConfigure(viewModel)
        let writes = await run.fixture.scriptClient.updatedProperties()

        #expect(writes.map(\.databaseID.rawValue) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.completedEntries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.result?.entries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.result?.failedTrackIDs.isEmpty == true)
        #expect(viewModel.result?.errorDescriptions.isEmpty == true)
        #expect(viewModel.trackStatuses["ram-1"] == .done)
        #expect(viewModel.trackStatuses["ram-2"] == .done)
        #expect(viewModel.trackStatuses["batch-year"] == nil)
        #expect(viewModel.failedTracks.isEmpty)
        #expect(viewModel.failedCount == 0)
        #expect(await run.pendingVerification.verificationTimestampUpdateCount() == 1)
        #expect(await run.timestampUpdates.count() == 0)
    }

    @Test("successful preflight entries stay visible after user batch cancellation")
    func successfulPreflightEntriesStayVisibleAfterUserBatchCancellation() async throws {
        let liveBatchHold = LiveBatchHold()
        let firstBatchTrack = batchYearTrack(id: "batch-year-1")
        let secondBatchTrack = batchYearTrack(id: "batch-year-2")
        let apiService = DashboardStateAPIService(
            year: 2013,
            confidence: 100,
            beforeAlbumYearLookup: {
                await liveBatchHold.holdOnce()
            }
        )
        var options = RandomAccessWorkflowFixtureOptions()
        options.apiService = apiService
        options.additionalEnrichedTracks = [firstBatchTrack, secondBatchTrack]
        options.additionalAppleScriptIDsByMusicKitID = [
            "batch-year-1": "as-batch-year-1",
            "batch-year-2": "as-batch-year-2",
        ]
        let fixture = makeRandomAccessWorkflowFixture(
            pendingVerificationService: WorkflowPendingVerificationService(entries: []),
            options: options
        )
        let viewModel = fixture.viewModel
        viewModel.mode = .fullLibrary
        viewModel.previewOnly = false
        viewModel.updateGenre = false
        viewModel.updateYear = true
        viewModel.forceYearLookup = true
        let preflightOutcome = PendingEntryOutcome(
            completed: [
                ChangeLogEntry(changeType: .yearUpdate, trackID: "ram-1", artist: "Daft Punk"),
                ChangeLogEntry(changeType: .yearUpdate, trackID: "ram-2", artist: "Daft Punk"),
            ],
            successfulTrackIDs: ["ram-1", "ram-2"],
            processedCount: 2
        )

        viewModel.startBatchProcessing(
            tracks: [firstBatchTrack, secondBatchTrack],
            preflightOutcome: preflightOutcome
        )
        await liveBatchHold.waitUntilHeld()
        viewModel.cancel()
        // cancel() flips the processor flag in a detached task; await it directly
        // so the flag is set before release() — otherwise a loaded runner can let
        // the batch finish both tracks and settle in .done instead of .configure.
        await fixture.cancelBatch()
        await liveBatchHold.release()

        try await waitForWorkflowToReturnToConfigure(viewModel)
        let writes = await fixture.scriptClient.updatedProperties()

        #expect(writes.map(\.databaseID.rawValue) == ["as-batch-year-1"])
        #expect(viewModel.completedEntries.map(\.trackID) == ["ram-1", "ram-2"])
        #expect(viewModel.result?.entries.map(\.trackID) == ["ram-1", "ram-2"])
        #expect(viewModel.result?.failedTrackIDs.isEmpty == true)
        #expect(viewModel.result?.errorDescriptions.isEmpty == true)
        #expect(viewModel.processedCount == 3)
        #expect(viewModel.totalCount == 4)
        #expect(viewModel.trackStatuses["ram-1"] == .done)
        #expect(viewModel.trackStatuses["ram-2"] == .done)
        #expect(viewModel.trackStatuses["batch-year-1"] == nil)
        #expect(viewModel.trackStatuses["batch-year-2"] == nil)
        #expect(viewModel.failedTracks.isEmpty)
        #expect(viewModel.failedCount == 0)
    }

    @Test("successful pending entries stay visible after preflight cancellation")
    func successfulPendingEntriesStayVisibleAfterPreflightCancellation() async throws {
        let pendingEntries = [
            randomAccessMemoriesPendingEntry(),
            pureRockFuryPendingEntry(),
        ]
        let pendingVerification = WorkflowPendingVerificationService(
            entries: pendingEntries,
            dueEntries: pendingEntries
        )
        let run = makeRandomAccessLiveBatchRun(
            pendingVerificationService: pendingVerification,
            cancellingWriteTrackIDs: ["as-batch-year"]
        )
        let viewModel = run.viewModel

        startRandomAccessLiveYearBatch(run)

        try await waitForWorkflowToReturnToConfigure(viewModel)
        let writes = await run.fixture.scriptClient.updatedProperties()
        let removals = await pendingVerification.removedAlbums()

        #expect(writes.map(\.databaseID.rawValue) == ["as-ram-1", "as-ram-2"])
        #expect(removals.contains { $0.artist == "Daft Punk" && $0.album == "Random Access Memories" })
        #expect(viewModel.completedEntries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.result?.entries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.result?.failedTrackIDs.isEmpty == true)
        #expect(viewModel.result?.errorDescriptions.isEmpty == true)
        #expect(viewModel.processedCount == 2)
        #expect(viewModel.trackStatuses["ram-1"] == .done)
        #expect(viewModel.trackStatuses["ram-2"] == .done)
        #expect(viewModel.trackStatuses["batch-year"] == nil)
        #expect(viewModel.failedTracks.isEmpty)
        #expect(viewModel.failedCount == 0)
        #expect(await pendingVerification.verificationTimestampUpdateCount() == 0)
        #expect(await run.timestampUpdates.count() == 0)
    }

    @Test("completed pending entries stay visible when timestamp update is cancelled")
    func completedPendingEntriesStayVisibleWhenTimestampUpdateIsCancelled() async throws {
        let pendingVerification = WorkflowPendingVerificationService(
            entries: [randomAccessMemoriesPendingEntry()],
            dueEntries: [randomAccessMemoriesPendingEntry()],
            timestampUpdateFailure: CancellationError()
        )
        let metered = MeteredTracksBox()
        let fixture = makeRandomAccessWorkflowFixture(
            pendingVerificationService: pendingVerification
        ) { options in
            options.tier = .free
            options.recordTrackUsage = { metered.count += $0 }
        }
        let viewModel = fixture.viewModel
        viewModel.mode = .pendingVerification

        viewModel.startPendingVerification(tracks: randomAccessMemoriesMusicKitTracks())

        try await waitForWorkflowToReturnToConfigure(viewModel)
        let writes = await fixture.scriptClient.updatedProperties()
        let removals = await pendingVerification.removedAlbums()

        #expect(writes.map(\.databaseID.rawValue) == ["as-ram-1", "as-ram-2"])
        #expect(removals.contains { $0.artist == "Daft Punk" && $0.album == "Random Access Memories" })
        #expect(viewModel.completedEntries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.result?.entries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.trackStatuses["ram-1"] == .done)
        #expect(viewModel.trackStatuses["ram-2"] == .done)
        #expect(viewModel.failedTracks.isEmpty)
        #expect(viewModel.failedCount == 0)
        #expect(await pendingVerification.verificationTimestampUpdateCount() == 0)
        #expect(metered.count == 2)
    }

    @Test("completed pending entries stay visible when timestamp update fails")
    func completedPendingEntriesStayVisibleWhenTimestampUpdateFails() async throws {
        let pendingVerification = WorkflowPendingVerificationService(
            entries: [randomAccessMemoriesPendingEntry()],
            dueEntries: [randomAccessMemoriesPendingEntry()],
            timestampUpdateFailure: PendingTimestampUpdateError.failed
        )
        let metered = MeteredTracksBox()
        let fixture = makeRandomAccessWorkflowFixture(
            pendingVerificationService: pendingVerification
        ) { options in
            options.tier = .free
            options.recordTrackUsage = { metered.count += $0 }
        }
        let viewModel = fixture.viewModel
        viewModel.mode = .pendingVerification

        viewModel.startPendingVerification(tracks: randomAccessMemoriesMusicKitTracks())

        try await waitForWorkflowToLeaveScanning(viewModel)
        let writes = await fixture.scriptClient.updatedProperties()
        let removals = await pendingVerification.removedAlbums()

        #expect(writes.map(\.databaseID.rawValue) == ["as-ram-1", "as-ram-2"])
        #expect(removals.contains { $0.artist == "Daft Punk" && $0.album == "Random Access Memories" })
        #expect(viewModel.completedEntries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.result?.entries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(viewModel.trackStatuses["ram-1"] == .done)
        #expect(viewModel.trackStatuses["ram-2"] == .done)
        #expect(viewModel.failedTracks.isEmpty)
        #expect(viewModel.failedCount == 0)
        if case let .error(message) = viewModel.phase {
            #expect(message == PendingTimestampUpdateError.failed.localizedDescription)
        } else {
            Issue.record("Expected timestamp update failure to keep workflow in error phase")
        }
        #expect(metered.count == 2)
    }

    @Test("pending timestamp failure stops the live batch")
    func timestampFailureStopsLiveBatch() async throws {
        let pendingVerification = WorkflowPendingVerificationService(
            entries: [randomAccessMemoriesPendingEntry()],
            dueEntries: [randomAccessMemoriesPendingEntry()],
            timestampUpdateFailure: PendingTimestampUpdateError.failed
        )
        let run = makeRandomAccessLiveBatchRun(pendingVerificationService: pendingVerification)
        let viewModel = run.viewModel

        startRandomAccessLiveYearBatch(run)

        try await waitForWorkflowToLeaveScanning(viewModel)

        #expect(viewModel.completedEntries.map(\.trackID) == ["as-ram-1", "as-ram-2"])
        #expect(await run.timestampUpdates.count() == 0)
        if case let .error(message) = viewModel.phase {
            #expect(message == PendingTimestampUpdateError.failed.localizedDescription)
        } else {
            Issue.record("Expected timestamp persistence failure to stop the live batch")
        }
    }

    @Test("completed pending writes are metered before an unknown outcome")
    func completedPendingWritesAreMeteredBeforeUnknownOutcome() async {
        let pendingEntries = [
            randomAccessMemoriesPendingEntry(),
            pureRockFuryPendingEntry(),
        ]
        let pendingVerification = WorkflowPendingVerificationService(
            entries: pendingEntries,
            dueEntries: pendingEntries
        )
        let clutchTrack = batchYearTrack()
        let metered = MeteredTracksBox()
        let fixture = makeRandomAccessWorkflowFixture(
            pendingVerificationService: pendingVerification
        ) { options in
            options.tier = .free
            options.outcomeTrackIDs = ["as-batch-year"]
            options.additionalEnrichedTracks = [clutchTrack]
            options.additionalAppleScriptIDsByMusicKitID = [clutchTrack.id: "as-batch-year"]
            options.recordTrackUsage = { metered.count += $0 }
        }
        let viewModel = fixture.viewModel
        viewModel.mode = .pendingVerification

        viewModel.startPendingVerification(
            tracks: randomAccessMemoriesMusicKitTracks() + [clutchTrack]
        )
        await viewModel.processingTask?.value

        let writes = await fixture.scriptClient.updatedProperties()
        #expect(writes.map(\.databaseID.rawValue) == ["as-ram-1", "as-ram-2"])
        #expect(metered.count == 2)
    }

    @Test("completed writes within one pending album are metered before an unknown outcome")
    func completedAlbumWritesAreMeteredBeforeUnknownOutcome() async {
        let pendingEntry = randomAccessMemoriesPendingEntry()
        let pendingVerification = WorkflowPendingVerificationService(
            entries: [pendingEntry],
            dueEntries: [pendingEntry]
        )
        let metered = MeteredTracksBox()
        let fixture = makeRandomAccessWorkflowFixture(
            pendingVerificationService: pendingVerification
        ) { options in
            options.tier = .free
            options.outcomeTrackIDs = ["as-ram-2"]
            options.recordTrackUsage = { metered.count += $0 }
        }
        let viewModel = fixture.viewModel
        viewModel.mode = .pendingVerification

        viewModel.startPendingVerification(tracks: randomAccessMemoriesMusicKitTracks())
        await viewModel.processingTask?.value

        let writes = await fixture.scriptClient.updatedProperties()
        #expect(writes.map(\.databaseID.rawValue) == ["as-ram-1"])
        #expect(metered.count == 1)
    }

    @Test("empty preflight cancellation clears stale batch result")
    func emptyPreflightCancellationClearsStaleBatchResult() async throws {
        let liveBatchHold = LiveBatchHold()
        let firstBatchTrack = batchYearTrack(id: "batch-year-1")
        let secondBatchTrack = batchYearTrack(id: "batch-year-2")
        let staleEntry = ChangeLogEntry(changeType: .yearUpdate, trackID: "stale", artist: "Archive")
        var options = RandomAccessWorkflowFixtureOptions()
        options.apiService = DashboardStateAPIService(
            year: 2013,
            confidence: 100,
            beforeAlbumYearLookup: {
                await liveBatchHold.holdOnce()
            }
        )
        options.additionalEnrichedTracks = [firstBatchTrack, secondBatchTrack]
        options.additionalAppleScriptIDsByMusicKitID = [
            "batch-year-1": "as-batch-year-1",
            "batch-year-2": "as-batch-year-2",
        ]
        let fixture = makeRandomAccessWorkflowFixture(
            pendingVerificationService: WorkflowPendingVerificationService(entries: []),
            options: options
        )
        let viewModel = fixture.viewModel
        viewModel.mode = .fullLibrary
        viewModel.previewOnly = false
        viewModel.updateGenre = false
        viewModel.updateYear = true
        viewModel.forceYearLookup = true
        viewModel.completedEntries = [staleEntry]
        viewModel.result = BatchUpdateResult(entries: [staleEntry], failedTrackIDs: [], errorDescriptions: [])

        viewModel.startBatchProcessing(tracks: [firstBatchTrack, secondBatchTrack])
        await liveBatchHold.waitUntilHeld()
        viewModel.cancel()
        // Same race as above: pin the processor's cancel flag before releasing the hold.
        await fixture.cancelBatch()
        await liveBatchHold.release()

        try await waitForWorkflowToReturnToConfigure(viewModel)

        #expect(viewModel.completedEntries.isEmpty)
        #expect(viewModel.result == nil)
        #expect(viewModel.trackStatuses.isEmpty)
        #expect(viewModel.failedTracks.isEmpty)
        #expect(viewModel.failedCount == 0)

        // The record must say what the user did: a cancelled run, not a
        // failed one (the BatchProcessorError.cancelled translation).
        await viewModel.processingTask?.value
        let batchRecords = await fixture.runRecords.records.filter { $0.intent == .batchUpdate }
        #expect(batchRecords.last?.state == .cancelled)
    }

    @Test("cancelling pending preflight does not start live batch")
    func cancellingPendingPreflightDoesNotStartLiveBatch() async throws {
        let pendingVerification = WorkflowPendingVerificationService(
            entries: [randomAccessMemoriesPendingEntry()],
            dueEntries: [randomAccessMemoriesPendingEntry()]
        )
        var options = RandomAccessWorkflowFixtureOptions()
        options.cancellingWriteTrackIDs = ["as-ram-1"]
        options.runMaintenancePreflight = { pendingDuePreflight() }
        let fixture = makeRandomAccessWorkflowFixture(
            pendingVerificationService: pendingVerification,
            options: options
        )
        let viewModel = fixture.viewModel
        viewModel.mode = .fullLibrary
        viewModel.previewOnly = false
        viewModel.updateGenre = false
        viewModel.updateYear = false

        viewModel.start(tracks: randomAccessMemoriesMusicKitTracks())

        try await waitForWorkflowToReturnToConfigure(viewModel)
        let writes = await fixture.scriptClient.updatedProperties()
        let removals = await pendingVerification.removedAlbums()

        #expect(writes.isEmpty)
        #expect(removals.isEmpty)
        #expect(viewModel.completedEntries.isEmpty)
        #expect(viewModel.trackStatuses.isEmpty)
        #expect(viewModel.failedTracks.isEmpty)
        #expect(viewModel.failedCount == 0)
        #expect(await pendingVerification.verificationTimestampUpdateCount() == 0)
    }
}

private enum PendingTimestampUpdateError: LocalizedError {
    case failed

    var errorDescription: String? {
        "Timestamp update failed"
    }
}
