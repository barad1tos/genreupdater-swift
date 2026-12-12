import Core
import Foundation
import SwiftData
@testable import Genre_Updater
@testable import Services

struct RecoverySetup {
    let dependencies: AppDependencies
    let processor: BatchProcessor
    let store: any RunRecordStore
    let undo: UndoCoordinator
    let changeLog: RecoveryChangeLogStore
    let trackStore: TrackDataStore
    let persistenceContainer: ModelContainer
    let directory: URL
}

extension ChangeLogStore {
    func saveEntry(_ entry: ChangeLogEntry) async throws {
        try await saveEntries([entry])
    }
}

extension ChangeLogEntry {
    init(
        changeType: ChangeType,
        trackID: String,
        artist: String,
        trackName: String = "",
        albumName: String = ""
    ) {
        self.init(
            id: UUID(),
            timestamp: .now,
            changeType: changeType,
            trackID: trackID,
            artist: artist,
            trackName: trackName,
            albumName: albumName
        )
    }
}

extension UndoCoordinator {
    func recordChange(_ entry: ChangeLogEntry) async throws {
        _ = await getHistory()
        history.append(entry)
        try await changeLogStore?.saveEntries([entry])
    }
}

/// SwiftData-backed history store with a controllable save failure for
/// app-level recovery tests.
actor RecoveryChangeLogStore: ChangeLogStore {
    struct SaveFailure: Error {}
    struct ReadFailure: Error {}

    private let base: ChangeLogDataStore
    private var shouldFailSaves = false
    private var shouldFailReads = false

    init(base: ChangeLogDataStore) {
        self.base = base
    }

    func failSaves() {
        shouldFailSaves = true
    }

    func resumeSaves() {
        shouldFailSaves = false
    }

    func failReads() {
        shouldFailReads = true
    }

    func resumeReads() {
        shouldFailReads = false
    }

    func saveEntry(_ entry: ChangeLogEntry) async throws {
        guard !shouldFailSaves else { throw SaveFailure() }
        try await base.saveEntry(entry)
    }

    func saveEntries(_ entries: [ChangeLogEntry]) async throws {
        guard !shouldFailSaves else { throw SaveFailure() }
        try await base.saveEntries(entries)
    }

    func loadAll() async throws -> [ChangeLogEntry] {
        guard !shouldFailReads else { throw ReadFailure() }
        return try await base.loadAll()
    }

    func loadRecent(limit: Int) async throws -> [ChangeLogEntry] {
        guard !shouldFailReads else { throw ReadFailure() }
        return try await base.loadRecent(limit: limit)
    }

    func delete(entryID: UUID) async throws {
        try await base.delete(entryID: entryID)
    }

    func deleteAll() async throws {
        try await base.deleteAll()
    }
}

struct RecoveryTrackIdentityFixture {
    let readID: String
    let appleScriptID: String?
    let artist: String
    let album: String
    let trackName: String
    let capturedAlbumArtist: String?

    init(
        readID: String = "read-1",
        appleScriptID: String? = "persistent-1",
        artist: String = "Artist",
        album: String = "Album",
        trackName: String = "Track",
        capturedAlbumArtist: String? = nil
    ) {
        self.readID = readID
        self.appleScriptID = appleScriptID
        self.artist = artist
        self.album = album
        self.trackName = trackName
        self.capturedAlbumArtist = capturedAlbumArtist
    }
}

struct RecoveryWorkChangeFixture {
    let oldValue: String?
    let newValue: String?
    let changeType: ChangeType
    let albumArtistChange: AlbumArtistChange?

    init(
        oldValue: String?,
        newValue: String?,
        changeType: ChangeType = .genreUpdate,
        albumArtistChange: AlbumArtistChange? = nil
    ) {
        self.oldValue = oldValue
        self.newValue = newValue
        self.changeType = changeType
        self.albumArtistChange = albumArtistChange
    }
}

struct RecoveryAlbumArtistFixture {
    let capturedValue: String?
    let change: AlbumArtistChange?

    init(capturedValue: String? = nil, change: AlbumArtistChange? = nil) {
        self.capturedValue = capturedValue
        self.change = change
    }
}

/// One track item for app-hosted recovery fixtures.
func recoveryWorkItem(
    state: WorkState,
    change fixtureChange: RecoveryWorkChangeFixture,
    id: UUID = UUID(),
    identity: RecoveryTrackIdentityFixture = RecoveryTrackIdentityFixture(),
    writeChange: WorkChange? = nil
) -> RunWorkItem {
    let target = WorkTarget.track(FixPlanItemIdentity(
        readID: identity.readID,
        appleScriptID: identity.appleScriptID,
        artist: identity.artist,
        album: identity.album,
        trackName: identity.trackName,
        albumArtist: identity.capturedAlbumArtist
    ))
    let change = WorkChange(
        changeType: fixtureChange.changeType,
        oldValue: fixtureChange.oldValue,
        newValue: fixtureChange.newValue,
        confidence: 90,
        source: "Library",
        albumArtistChange: fixtureChange.albumArtistChange
    )
    if let writeChange {
        return RunWorkItem(
            id: id,
            target: target,
            change: change,
            state: state,
            detail: nil,
            writeChange: writeChange
        )
    }
    return RunWorkItem(id: id, target: target, change: change, state: state)
}

func recoveryRunRecord(recoveryID: UUID?, workItems: [RunWorkItem]) -> RunRecord {
    let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
    let scope = ProcessingScopeSnapshot.capture(
        requestedTestArtists: [],
        knownTrackCount: 1,
        createdAt: startedAt,
        reason: "recovery-test"
    )
    let input = FixPlanWriteInput(
        target: FixPlanWriteTarget(
            planID: FixPlanID(),
            planRevision: .initial,
            decisionRevision: .initial
        ),
        scope: scope,
        admission: workflowProcessingAdmission(scope: scope),
        configuration: RunConfig(
            capturedAt: startedAt,
            writeAuthority: .reviewedPlan,
            automation: .manualOnly,
            scopeID: scope.id,
            settings: FixPlanConfig.capture(
                configuration: AppConfiguration(),
                options: UpdateOptions(),
                capturedAt: startedAt
            ),
            hadRecoveryHold: false
        ),
        workItems: workItems
    )
    let lifecycle = RunLifecycleSnapshot(
        request: .manualWrite(input: input),
        scope: scope,
        startedAt: startedAt,
        phase: .suspended(.recoverable)
    )
    return RunRecord(
        lifecycle: lifecycle,
        transitions: [
            RunLifecycleTransition(state: .created, timestamp: startedAt),
            RunLifecycleTransition(state: .writing, timestamp: startedAt),
            RunLifecycleTransition(state: .recoverable, timestamp: startedAt),
        ],
        recoveryID: recoveryID,
        syncSummary: nil,
        failureMessage: "Unknown write outcome",
        finishedAt: nil
    )
}

/// One write-uncertain run record bound to a recovery hold, plus its item.
func uncertainRunRecord(
    recoveryID: UUID?,
    itemState: WorkState = .attempted,
    oldValue: String? = "Rock",
    newValue: String? = "Stoner Rock",
    changeType: ChangeType = .genreUpdate,
    albumArtist: RecoveryAlbumArtistFixture = RecoveryAlbumArtistFixture(),
    writeChange: WorkChange? = nil
) -> (record: RunRecord, item: RunWorkItem) {
    let item = recoveryWorkItem(
        state: itemState,
        change: RecoveryWorkChangeFixture(
            oldValue: oldValue,
            newValue: newValue,
            changeType: changeType,
            albumArtistChange: albumArtist.change
        ),
        identity: RecoveryTrackIdentityFixture(capturedAlbumArtist: albumArtist.capturedValue),
        writeChange: writeChange
    )
    return (recoveryRunRecord(recoveryID: recoveryID, workItems: [item]), item)
}

func makeRelaunchedStore(
    seeding record: RunRecord
) async throws -> (store: RunRecordDataStore, directory: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("RecoveryRun-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    do {
        let storeURL = directory.appendingPathComponent("GenreUpdater.store")
        let schema = ModelContainerFactory.makeSchema()
        let configuration = ModelConfiguration(
            "RecoveryClearSeed",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        try await RunRecordDataStore(modelContainer: container).upsert(record)
        let relaunchedConfiguration = ModelConfiguration(
            "RecoveryClearRelaunch",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none
        )
        let relaunchedContainer = try ModelContainer(
            for: schema,
            configurations: [relaunchedConfiguration]
        )
        return (RunRecordDataStore(modelContainer: relaunchedContainer), directory)
    } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
    }
}

@MainActor
func makeArtistRecovery(store: RunRecordDataStore, recoveryID: UUID) async throws -> RecoverySetup {
    let setup = try await makeRecoverySetup(store: store)
    _ = await setup.processor.beginRecoveryHold(id: recoveryID)
    try await setup.trackStore.seedMirror([Track(
        id: "persistent-1",
        name: "Track",
        artist: "Artist",
        album: "Album",
        albumArtist: "Various Artists",
        appleScriptID: "persistent-1"
    )])
    setup.dependencies.installTestAvailability(RecoveryAvailability(checks: RecoveryAvailability.Checks(
        isMusicAppRunning: { true },
        areScriptsInstalled: { true }
    )))
    setup.dependencies.recoveryVerifier = RecoveryScriptStub(tracks: [
        Track(
            id: "persistent-1",
            name: "Track",
            artist: "Renamed Artist",
            album: "Album",
            albumArtist: "Various Artists",
            appleScriptID: "persistent-1"
        ),
    ])
    return setup
}

/// Wraps a real store and fails the first N recovery reads, so tests can
/// drive the synthetic-hold path and then let the store recover.
actor FlakyRecoveryStore: RunRecordStore {
    struct StoreDown: Error {}

    private let base: any RunRecordStore
    private var failingReads: Int
    private var failingUpserts: Int

    init(base: any RunRecordStore, failingReads: Int = 0, failingUpserts: Int = 0) {
        self.base = base
        self.failingReads = failingReads
        self.failingUpserts = failingUpserts
    }

    func recoveryRecords() async throws -> RunReportPage {
        if failingReads > 0 {
            failingReads -= 1
            throw StoreDown()
        }
        return try await base.recoveryRecords()
    }

    func upsert(_ record: RunRecord) async throws {
        if failingUpserts > 0 {
            failingUpserts -= 1
            throw StoreDown()
        }
        try await base.upsert(record)
    }

    func checkpoint(_ checkpoint: WorkCheckpoint, runID: RunID) async throws {
        try await base.checkpoint(checkpoint, runID: runID)
    }

    func loadAll() async throws -> [RunRecord] {
        try await base.loadAll()
    }

    func record(for runID: RunID) async throws -> RunRecord? {
        try await base.record(for: runID)
    }

    func prune(keepingLatest limit: Int) async throws -> Int {
        try await base.prune(keepingLatest: limit)
    }

    func claimRecovery(for runID: RunID, id: UUID, at timestamp: Date) async throws -> UUID? {
        try await base.claimRecovery(for: runID, id: id, at: timestamp)
    }

    func closeCorruptedRun(_ runID: RunID, at finishedAt: Date) async throws -> Bool {
        try await base.closeCorruptedRun(runID, at: finishedAt)
    }

    func closeReadOnlyCorruption(_ runID: RunID, at finishedAt: Date) async throws -> Bool {
        try await base.closeReadOnlyCorruption(runID, at: finishedAt)
    }

    func reports(matching query: RunReportQuery) async throws -> RunReportPage {
        try await base.reports(matching: query)
    }

    func reportItems(matching query: RunReportItemQuery) async throws -> RunReportItemPage {
        try await base.reportItems(matching: query)
    }

    func resolvedRecoveryRun(recoveryID: UUID) async throws -> RunID? {
        try await base.resolvedRecoveryRun(recoveryID: recoveryID)
    }

    func continuations(of runID: RunID) async throws -> [RunID] {
        try await base.continuations(of: runID)
    }

    func retainedPlanIDs() async throws -> Set<FixPlanID>? {
        try await base.retainedPlanIDs()
    }
}

actor SuspendedRecoveryVerifier: MusicAppVerifying {
    private let tracks: [Track]
    private var isEntered = false
    private var isReleased = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(tracks: [Track]) {
        self.tracks = tracks
    }

    func fetchMetadata(for databaseIDs: [MusicDatabaseTrackID]) async throws -> [Track] {
        isEntered = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        if !isReleased {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return databaseIDs.compactMap { databaseID in
            tracks.first { $0.databaseID == databaseID }
        }
    }

    func waitUntilEntered() async {
        guard !isEntered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        isReleased = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

/// Serves canned tracks for recovery observation in app-hosted tests.
actor RecoveryScriptStub: MusicAppMutating, MusicAppVerifying {
    private let tracks: [Track]

    init(tracks: [Track]) {
        self.tracks = tracks
    }

    func fetchMetadata(for databaseIDs: [MusicDatabaseTrackID]) async throws -> [Track] {
        databaseIDs.compactMap { databaseID in
            tracks.first { $0.databaseID == databaseID }
        }
    }

    func update(
        _: MusicTrackUpdate,
        onAttempt: @escaping WriteAttemptHook
    ) async throws -> MusicWriteResult {
        try await onAttempt()
        throw AppleScriptBridgeError.scriptNotFound(name: "update_property", searchPath: URL(filePath: "/dev/null"))
    }

    func update(
        _: [MusicTrackUpdate],
        onAttempt _: @escaping WriteAttemptHook
    ) async throws {
        // The stub never dispatches batch writes.
    }
}

func makeFixtureCheckpointManager(directory: URL, recoverySuiteName: String? = nil) -> CheckpointManager {
    CheckpointManager(
        directory: directory,
        recoverySuiteName: recoverySuiteName ?? directory.appendingPathComponent("recovery-defaults").path
    )
}

@MainActor
func makeRecoverySetup(
    store: (any RunRecordStore)? = nil,
    effectCache: GRDBCacheService? = nil
) async throws -> RecoverySetup {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Recovery-\(UUID().uuidString)")
    let processor = BatchProcessor(
        checkpointManager: makeFixtureCheckpointManager(directory: directory),
        featureGate: FeatureGate(fixedTier: .pro)
    )
    let store = try store ?? RunRecordDataStore(modelContainer: ModelContainerFactory.createInMemory())
    let persistenceContainer = try ModelContainerFactory.createInMemory()
    let changeLog = RecoveryChangeLogStore(
        base: ChangeLogDataStore(modelContainer: persistenceContainer)
    )
    let trackStore = TrackDataStore(modelContainer: persistenceContainer)
    let undo = UndoCoordinator(
        musicApp: RecoveryScriptStub(tracks: []),
        stores: .init(changeLog: changeLog),
        directory: directory.appendingPathComponent("undo", isDirectory: true)
    )
    let fixture = try makeFixture(testArtists: [], runRecordStore: store)
    fixture.dependencies.configureLibraryPersistenceForTesting(
        trackStore: trackStore,
        runRecordStore: store,
        cache: effectCache
    )
    fixture.dependencies.installTestWrites(TestWriteServices(
        batchProcessor: processor,
        undoCoordinator: undo,
        runRecordStore: store
    ))
    let orchestrator = RunOrchestrator(dependencies: .init(
        synchronizeLibrary: { scope in SyncResult().committed(to: scope) },
        persistRunRecord: { try await store.upsert($0) },
        write: fixture.dependencies.writeDependencies(
            store: store,
            processor: processor,
            writeFixPlan: { _, _, _ in
                BatchUpdateResult(entries: [], failedTrackIDs: [], errorDescriptions: [])
            }
        )
    ))
    await fixture.dependencies.installTestOrchestrator(orchestrator)
    return RecoverySetup(
        dependencies: fixture.dependencies,
        processor: processor,
        store: store,
        undo: undo,
        changeLog: changeLog,
        trackStore: trackStore,
        persistenceContainer: persistenceContainer,
        directory: directory
    )
}

func insertCorruptedRun(
    id: UUID,
    state: RunLifecycleState,
    intentRaw: String = RunIntent.writeFixes.rawValue,
    transitionsData: Data = Data([0xDE, 0xAD, 0xBE, 0xEF]),
    into container: ModelContainer
) throws {
    let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
    let scope = ProcessingScopeSnapshot.capture(
        requestedTestArtists: [],
        knownTrackCount: 1,
        createdAt: startedAt,
        reason: "recovery-test"
    )
    let context = ModelContext(container)
    let record = try PersistedRunRecord(
        runID: id,
        intentRaw: intentRaw,
        stateRaw: state.rawValue,
        scopeData: JSONEncoder().encode(scope),
        transitionsData: transitionsData,
        startedAt: startedAt,
        finishedAt: nil
    )
    record.failureMessage = "Corrupted recovery record"
    context.insert(record)
    try context.save()
}
