import Core
import Foundation
import Services
import Testing
@testable import Genre_Updater

@Suite("Run write runtime")
@MainActor
struct RunRuntimeTests {
    @Test("Manual Run re-reads authoritative metadata and converges idempotently")
    func manualRunIsIdempotent() async throws {
        var configuration = AppConfiguration()
        configuration.runtime.dryRun = true
        configuration.processing.defaultUpdateBehavior = .genreOnly
        configuration.genreUpdate.overrideExisting = true
        configuration.cleaning.genreMappings = ["Rock": "Metal"]
        configuration.yearRetrieval.enabled = false

        let storedTrack = Track(
            id: "AS-1",
            name: "Track 1",
            artist: "In Flames",
            album: "Battles",
            genre: "Metal",
            year: 2016,
            dateAdded: Date(timeIntervalSince1970: 50),
            trackStatus: TrackKind.subscription.rawValue,
            appleScriptID: "AS-1"
        )
        let liveTrack = Track(
            id: "AS-1",
            name: "Track 1",
            artist: "In Flames",
            album: "Battles",
            genre: "Rock",
            year: 2019,
            dateAdded: Date(timeIntervalSince1970: 50),
            trackStatus: TrackKind.subscription.rawValue,
            appleScriptID: "AS-1"
        )
        let fixture = try await makeCompositionFixture(
            configuration: configuration,
            track: storedTrack,
            observedTrack: liveTrack
        )
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let initialRevision = try await fixture.store.loadMirrorSnapshot().revision
        let firstResult = try await fixture.dependencies.submitManualRun()
        let convergedRevision = try await fixture.store.loadMirrorSnapshot().revision
        let convergedTrack = try #require(await fixture.store.getTrack(byID: storedTrack.id))
        #expect(firstResult.lifecycle?.configuration?.mode == .preview)
        #expect(firstResult.lifecycle?.failureMessage == nil)
        #expect(convergedTrack.genre == "Rock")
        let firstPlan = try #require(try await fixture.planStore.latestPlan())
        let secondResult = try await fixture.dependencies.submitManualRun()
        let secondPlan = try #require(try await fixture.planStore.latestPlan())

        let requests = await fixture.observer.recordedObservationRequests()
        let persistedTrack = try #require(await fixture.store.getTrack(byID: storedTrack.id))
        #expect(requests.map(\.refresh) == [.force, .force])
        #expect(persistedTrack.year == 2019)
        #expect(convergedRevision != initialRevision)
        #expect(firstResult.lifecycle?.state == .completed)
        #expect(secondResult.lifecycle?.failureMessage == nil)
        #expect(secondResult.lifecycle?.state == .completed)
        #expect(firstPlan.sourceRunID == firstResult.lifecycle?.runID)
        #expect(secondPlan.sourceRunID == secondResult.lifecycle?.runID)
        #expect(firstPlan.id != secondPlan.id)
        #expect(firstPlan.items.map(PlanItemOutcome.init) == secondPlan.items.map(PlanItemOutcome.init))
        #expect(firstPlan.items.map(\.changeType) == [.genreUpdate])
        #expect(firstPlan.items.map(\.oldValue) == ["Rock"])
        #expect(firstPlan.items.map(\.newValue) == ["Metal"])
    }

    @Test("headless scheduled auto-fix uses the app composition end to end")
    func headlessAutoFixUsesAppComposition() async throws {
        var configuration = AppConfiguration()
        configuration.runtime.dryRun = false
        configuration.runtime.automationStrategy = .scheduled
        configuration.processing.defaultUpdateBehavior = .genreOnly
        configuration.genreUpdate.overrideExisting = true
        configuration.cleaning.genreMappings = ["Rock": "Metal"]
        configuration.yearRetrieval.enabled = false
        configuration.experimental.batchUpdatesEnabled = true

        let track = Track(
            id: "AS-1",
            name: "Track 1",
            artist: "Artist",
            album: "Album",
            genre: "Rock",
            dateAdded: Date(timeIntervalSince1970: 50),
            trackStatus: TrackKind.subscription.rawValue,
            appleScriptID: "AS-1"
        )
        let fixture = try await makeCompositionFixture(configuration: configuration, track: track)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let directChanges = try await fixture.proposedChanges(configuration: configuration)
        #expect(directChanges.map(\.changeType) == [.genreUpdate])

        await fixture.dependencies.submitScheduledProcessing()

        let records = try await fixture.runStore.loadAll().filter { $0.finishedAt != nil }
        let plan = try #require(try await fixture.planStore.latestPlan())
        #expect(records.map(\.intent) == [.writeFixes, .previewFixes])
        #expect(records.first?.configuration?.writeAuthority == .automaticPlan)
        #expect(plan.configuration.forceYearLookup == false)
        #expect(records.first?.writeSummary?.applied == 1)
        #expect(await fixture.script.storedTrack(id: track.id)?.genre == "Metal")
        #expect(await fixture.observer.recordedObservationRequests().map(\.refresh) == [.fast])
        #expect(await fixture.tracker.getLastRunTimestamp() != nil)
        #expect(fixture.dependencies.lastIncrementalRunTimestamp != nil)
    }

    @Test("Live Free access overrides captured paid cache settings")
    func freeAccessOverridesCapturedCache() async throws {
        let track = Track(id: "cache-track", name: "Track", artist: "Artist", album: "Album")
        let script = RuntimeScriptSpy(track: track)
        let services = RunServiceFactory(
            makeMusicAccess: { _ in
                RunMusicAccess(identifier: script, writer: script, observer: MusicAppTestObserver(tracks: [track]))
            },
            makePendingVerification: { _ in nil }
        )

        let prepared = try await services.prepareObservation(id: UUID(), configuration: AppConfiguration())
        #expect(prepared.observer is MusicAppTestObserver)
        let runtime = try await makeRuntime(
            services: services,
            script: script,
            track: track,
            gate: FeatureGate(fixedTier: .free)
        )
        var captured = AppConfiguration()
        captured.runtime.cacheTTLSeconds = 7200
        captured.runtime.maxGenericEntries = 20000
        captured.caching.defaultTTLSeconds = 3600
        captured.caching.negativeResultTTL = 7200
        captured.caching.librarySnapshot.enabled = false
        captured.caching.librarySnapshot.maxAgeHours = 72
        captured.processing.cacheTTLDays = 30

        let effective = runtime.cacheConfiguration(for: captured)
        let defaults = AppConfiguration()

        #expect(effective.runtime.cacheTTLSeconds == defaults.runtime.cacheTTLSeconds)
        #expect(effective.runtime.maxGenericEntries == defaults.runtime.maxGenericEntries)
        #expect(effective.caching.defaultTTLSeconds == defaults.caching.defaultTTLSeconds)
        #expect(effective.caching.negativeResultTTL == defaults.caching.negativeResultTTL)
        #expect(effective.caching.librarySnapshot.enabled == defaults.caching.librarySnapshot.enabled)
        #expect(effective.caching.librarySnapshot.maxAgeHours == defaults.caching.librarySnapshot.maxAgeHours)
        #expect(effective.processing.cacheTTLDays == defaults.processing.cacheTTLDays)
    }

    @Test("write runtime preserves captured write settings")
    func usesCapturedSettings() async throws {
        let track = Track(
            id: "AS-1",
            name: "Track 1",
            artist: "Artist",
            album: "Album",
            genre: "Rock",
            year: 2000,
            trackStatus: TrackKind.subscription.rawValue,
            appleScriptID: "AS-1"
        )
        let script = RuntimeScriptSpy(track: track)
        let config = RuntimeConfigProbe()
        let services = RunServiceFactory(
            makeMusicAccess: { configuration in
                await config.record(configuration)
                return RunMusicAccess(
                    identifier: script,
                    writer: script,
                    observer: MusicAppTestObserver(tracks: [track])
                )
            },
            makePendingVerification: { _ in
                // This runtime test does not exercise pending verification.
                nil
            }
        )
        let runtime = try await makeRuntime(services: services, script: script, track: track)
        let scope = ProcessingScopeSnapshot.capture(
            requestedTestArtists: ["Artist"],
            knownTrackCount: 1,
            createdAt: Date(timeIntervalSince1970: 100),
            reason: "write-runtime-test"
        )
        let planConfig = makePlanConfig()

        let writer = try await runtime.makeWrite(configuration: planConfig, scope: scope)
        let result = try await writer.coordinator.applyAcceptedChanges(
            makeChanges(track: track),
            progressHandler: { _ in }
        )

        #expect(result.appliedOperationCount == 2)
        #expect(await script.batchCalls.count == 1)
        let databaseID = try #require(MusicDatabaseTrackID(rawValue: "AS-1"))
        #expect(await script.metadataFetches == [[databaseID]])
        let captured = try #require(await config.last)
        #expect(captured.experimental.batchUpdatesEnabled)
        #expect(captured.experimental.maxBatchSize == 4)
        #expect(captured.applescript.batchProcessing.idsBatchSize == 7)
        #expect(captured.applescript.timeouts.idsBatchFetch == .seconds(45))
        #expect(captured.development.testArtists == ["Artist"])
    }

    @Test("Run-scoped writes succeed when effect delivery fails and retain pending effects")
    func runScopedWriteRetainsFailedEffects() async throws {
        let track = Track(
            id: "AS-1",
            name: "Track 1",
            artist: "Artist",
            album: "Album",
            genre: "Rock",
            trackStatus: TrackKind.subscription.rawValue,
            appleScriptID: "AS-1"
        )
        let script = RuntimeScriptSpy(track: track)
        let services = RunServiceFactory(
            makeMusicAccess: { _ in
                RunMusicAccess(
                    identifier: script,
                    writer: script,
                    observer: MusicAppTestObserver(tracks: [track])
                )
            },
            makePendingVerification: { _ in nil }
        )
        let runtime = try await makeRuntime(
            services: services,
            script: script,
            track: track,
            enablesFailingEffectDrain: true
        )
        let scope = ProcessingScopeSnapshot.capture(
            requestedTestArtists: ["Artist"],
            knownTrackCount: 1,
            createdAt: Date(timeIntervalSince1970: 100),
            reason: "write-effect-drain-test"
        )
        let writer = try await runtime.makeWrite(configuration: makePlanConfig(), scope: scope)
        let change = ProposedChange(
            track: track,
            changeType: .genreUpdate,
            oldValue: "Rock",
            newValue: "Metal",
            confidence: 90,
            source: "runtime-test"
        )

        let result = try await writer.coordinator.applyAcceptedChanges([change], progressHandler: { _ in
            // Intentionally empty: this test asserts final write state, not progress events.
        })

        #expect(result.entries.count == 1)
        #expect(await script.storedTrack(id: track.id)?.genre == "Metal")
        #expect(try await runtime.store.getTrack(byID: track.id)?.genre == "Metal")
        #expect(try await runtime.store.pendingMirrorEffects().map(\.effect) == [
            .invalidateSnapshot,
            .refreshProjections,
        ])
    }

    private func makeRuntime(
        services: RunServiceFactory,
        script: RuntimeScriptSpy,
        track: Track,
        gate: FeatureGate = FeatureGate(fixedTier: .pro),
        enablesFailingEffectDrain: Bool = false
    ) async throws -> RunRuntimeFactory {
        let container = try ModelContainerFactory.createInMemory()
        let store = TrackDataStore(modelContainer: container)
        try await store.initialize()
        try await store.seedMirror([track])
        let cache = try GRDBCacheService.createInMemory()
        try await cache.initialize()
        let mapper = TrackIDMapper()
        await mapper.seedKnownMappings([(musicKitTrack: track, appleScriptTrack: track)])
        let effectDrain = enablesFailingEffectDrain
            ? MirrorEffectDrain(store: store, cache: cache, snapshot: nil, projections: nil)
            : nil
        return RunRuntimeFactory(
            services: services,
            store: store,
            effectDrain: effectDrain,
            gate: gate,
            cache: cache,
            undo: UndoCoordinator(musicApp: script),
            mapper: mapper,
            reachability: nil,
            discogsAccessStore: DiscogsAccessStore(),
            analytics: nil
        )
    }

    @Test("album target narrows only an existing artist scope")
    func targetNarrowsArtistScope() async throws {
        let track = Track(id: "t", name: "Song", artist: "Clutch", album: "Blast Tyrant")
        let script = RuntimeScriptSpy(track: track)
        let services = RunServiceFactory(
            makeMusicAccess: { _ in
                RunMusicAccess(identifier: script, writer: script, observer: MusicAppTestObserver(tracks: [track]))
            },
            makePendingVerification: { _ in
                // Scope derivation needs no pending verification.
                nil
            }
        )
        let factory = try await makeRuntime(services: services, script: script, track: track)
        let fullLibrary = ProcessingScopeSnapshot.capture(
            requestedTestArtists: [],
            knownTrackCount: nil,
            createdAt: Date(timeIntervalSince1970: 100),
            reason: "sync-scope-pin"
        )
        let scoped = ProcessingScopeSnapshot.capture(
            requestedTestArtists: ["Clutch", "Mastodon"],
            knownTrackCount: nil,
            createdAt: Date(timeIntervalSince1970: 100),
            reason: "sync-scope-pin"
        )
        let target = FixPlanAlbumTarget(artist: "Clutch", album: "Blast Tyrant")
        let foreignTarget = FixPlanAlbumTarget(artist: "Anthrax", album: "Among the Living")

        // No target: the scope passes through untouched.
        #expect(factory.targetedArtistScope(scope: fullLibrary, albumTarget: nil).isEmpty)
        // Full library + target does NOT narrow: the empty allow-list
        // passes every artist spelling; narrowing to the grouping
        // artist would drop feat-suffixed tracks at the coordinator
        // gate (identity-aware narrowing is ledgered).
        #expect(factory.targetedArtistScope(scope: fullLibrary, albumTarget: target).isEmpty)
        // In-scope target narrows to that artist — a strict subset of
        // the scope's own gate semantics.
        #expect(factory.targetedArtistScope(scope: scoped, albumTarget: target) == ["Clutch"])
        // Case-divergent spelling still narrows (normalized compare).
        let casedTarget = FixPlanAlbumTarget(artist: "CLUTCH", album: "Blast Tyrant")
        #expect(factory.targetedArtistScope(scope: scoped, albumTarget: casedTarget) == ["CLUTCH"])
        // Out-of-scope target fails OPEN to the scope — never widen.
        #expect(factory.targetedArtistScope(scope: scoped, albumTarget: foreignTarget)
            == scoped.normalizedTestArtists)
        // An unknown/blank target artist can never widen the read.
        let blankTarget = FixPlanAlbumTarget(artist: "   ", album: "Untitled")
        #expect(factory.targetedArtistScope(scope: scoped, albumTarget: blankTarget)
            == scoped.normalizedTestArtists)
    }

    private func makePlanConfig() -> FixPlanConfig {
        var configuration = AppConfiguration()
        configuration.development.testArtists = ["Live Artist"]
        configuration.experimental.batchUpdatesEnabled = true
        configuration.experimental.maxBatchSize = 4
        configuration.applescript.batchProcessing.idsBatchSize = 7
        configuration.applescript.timeouts.idsBatchFetch = .seconds(45)
        return FixPlanConfig.capture(
            configuration: configuration,
            options: UpdateOptions(),
            capturedAt: Date(timeIntervalSince1970: 100)
        )
    }

    private func makeChanges(track: Track) -> [ProposedChange] {
        [
            ProposedChange(
                track: track,
                changeType: .genreUpdate,
                oldValue: "Rock",
                newValue: "Metal",
                confidence: 90,
                source: "runtime-test"
            ),
            ProposedChange(
                track: track,
                changeType: .yearUpdate,
                oldValue: "2000",
                newValue: "2001",
                confidence: 90,
                source: "runtime-test"
            )
        ]
    }
}

private struct CompositionFixture {
    let dependencies: AppDependencies
    let runStore: RunRecordDataStore
    let script: RuntimeScriptSpy
    let tracker: IncrementalRunTracker
    let directory: URL
    let runtime: RunRuntimeFactory
    let store: TrackDataStore
    let observer: MusicAppTestObserver
    let planStore: FixPlanDataStore

    @MainActor
    func proposedChanges(configuration: AppConfiguration) async throws -> [ProposedChange] {
        let capturedAt = Date(timeIntervalSince1970: 100)
        let scope = ProcessingScopeSnapshot.capture(
            requestedTestArtists: [],
            knownTrackCount: 1,
            createdAt: capturedAt,
            reason: "composition-positive-control"
        )
        let planConfiguration = FixPlanConfig.capture(
            configuration: configuration,
            options: PreviewRunOptions.make(configuration: configuration, updateGenre: true, updateYear: false),
            capturedAt: capturedAt
        )
        let tracks = try await store.loadMirrorSnapshot().presentTracks
        let preview = try await runtime.makePreview(configuration: planConfiguration, scope: scope)
        try await preview.refreshIdentity(tracks, scope)
        let albums = await preview.albumContext(tracks)
        let artists = await preview.artistContext(tracks)
        guard let track = tracks.first else { return [] }
        return try await preview.determineChanges(
            track,
            albums[track.id] ?? [],
            artists[track.id] ?? [],
            planConfiguration.determinationOptions,
            YearRunScope()
        )
    }
}

private struct PlanItemOutcome: Equatable {
    let readID: String
    let changeType: ChangeType
    let oldValue: String?
    let newValue: String?
    let confidence: Int
    let source: String

    init(_ item: FixPlanItem) {
        readID = item.identity.readID
        changeType = item.changeType
        oldValue = item.oldValue
        newValue = item.newValue
        confidence = item.confidence
        source = item.source
    }
}

private struct CompositionServices {
    let script: RuntimeScriptSpy
    let observer: MusicAppTestObserver
    let store: TrackDataStore
    let planStore: FixPlanDataStore
    let runStore: RunRecordDataStore
    let cache: GRDBCacheService
    let gate: FeatureGate
    let undo: UndoCoordinator
    let mapper: TrackIDMapper
    let discogsAccess: DiscogsAccessStore

    var runtime: RunRuntimeFactory {
        RunRuntimeFactory(
            services: RunServiceFactory(
                makeMusicAccess: { _ in
                    RunMusicAccess(identifier: script, writer: script, observer: observer)
                },
                makePendingVerification: { _ in nil }
            ),
            store: store,
            effectDrain: nil,
            gate: gate,
            cache: cache,
            undo: undo,
            mapper: mapper,
            reachability: nil,
            discogsAccessStore: discogsAccess,
            analytics: nil
        )
    }
}

@MainActor
private func makeCompositionFixture(
    configuration: AppConfiguration,
    track: Track,
    observedTrack: Track? = nil
) async throws -> CompositionFixture {
    let dependencies = AppDependencies(
        configurationLoader: { configuration },
        configurationSaver: { savedConfiguration in _ = savedConfiguration }
    )
    let services = try await makeCompositionServices(
        track: track,
        observedTrack: observedTrack,
        discogsAccess: dependencies.discogsAccessStore
    )
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("RunComposition-\(UUID().uuidString)")
    let processor = BatchProcessor(
        checkpointManager: makeFixtureCheckpointManager(directory: directory),
        featureGate: services.gate
    )
    let tracker = IncrementalRunTracker(
        logsBaseDirectory: directory.path,
        lastIncrementalRunFile: "last-run.txt"
    )
    dependencies.installTestFeatureGate(services.gate)
    dependencies.installTestIncrementalRunTracker(tracker)
    dependencies.configureLibraryPersistenceForTesting(
        trackStore: services.store,
        runRecordStore: services.runStore,
        fixPlanStore: services.planStore,
        cache: services.cache
    )
    dependencies.installTestWrites(TestWriteServices(
        batchProcessor: processor,
        undoCoordinator: services.undo,
        mapper: services.mapper,
        fixPlanStore: services.planStore,
        runRecordStore: services.runStore
    ))
    let syncService = try LibrarySyncService(
        trackStore: services.store,
        effectDrain: dependencies.mirrorEffectDrain,
        runtimeConfiguration: LibrarySyncRuntimeConfiguration(configuration: configuration),
        observer: services.observer
    )
    let orchestrator = dependencies.makeRunOrchestrator(
        syncService: syncService,
        runRecordStore: services.runStore,
        processor: processor,
        runtimeFactory: services.runtime
    )
    await dependencies.installTestOrchestrator(orchestrator)
    return CompositionFixture(
        dependencies: dependencies,
        runStore: services.runStore,
        script: services.script,
        tracker: tracker,
        directory: directory,
        runtime: services.runtime,
        store: services.store,
        observer: services.observer,
        planStore: services.planStore
    )
}

@MainActor
private func makeCompositionServices(
    track: Track,
    observedTrack: Track? = nil,
    discogsAccess: DiscogsAccessStore
) async throws -> CompositionServices {
    let authoritativeTrack = observedTrack ?? track
    let script = RuntimeScriptSpy(track: authoritativeTrack)
    let container = try ModelContainerFactory.createInMemory()
    let store = TrackDataStore(modelContainer: container)
    try await store.initialize()
    try await store.seedMirror([track])
    let cache = try GRDBCacheService.createInMemory()
    try await cache.initialize()
    let mapper = TrackIDMapper()
    await mapper.seedKnownMappings([(musicKitTrack: track, appleScriptTrack: track)])
    return CompositionServices(
        script: script,
        observer: MusicAppTestObserver(tracks: [authoritativeTrack]),
        store: store,
        planStore: FixPlanDataStore(modelContainer: container),
        runStore: RunRecordDataStore(modelContainer: container),
        cache: cache,
        gate: FeatureGate(fixedTier: .pro),
        undo: UndoCoordinator(musicApp: script),
        mapper: mapper,
        discogsAccess: discogsAccess
    )
}

private actor RuntimeConfigProbe {
    private(set) var last: AppConfiguration?

    func record(_ configuration: AppConfiguration) {
        last = configuration
    }
}

private actor RuntimeScriptSpy: MusicAppIdentifying, MusicAppMutating, MusicAppVerifying {
    private var tracks: [String: Track]
    private(set) var metadataFetches: [[MusicDatabaseTrackID]] = []
    private(set) var batchCalls: [[MusicTrackUpdate]] = []

    init(track: Track) {
        tracks = [track.id: track]
    }

    func fetchMetadata(for databaseIDs: [MusicDatabaseTrackID]) async throws -> [Track] {
        metadataFetches.append(databaseIDs)
        return databaseIDs.compactMap { tracks[$0.rawValue] }
    }

    func fetchIdentityMetadata(scopedTo artists: [String]) async throws -> [Track] {
        ArtistAllowList.filter(Array(tracks.values), allowedArtists: artists)
    }

    func update(
        _ update: MusicTrackUpdate,
        onAttempt: @escaping WriteAttemptHook
    ) async throws -> MusicWriteResult {
        apply(
            property: update.property,
            value: update.value,
            databaseID: update.databaseID.rawValue
        )
        try await onAttempt()
        return .changed
    }

    func update(
        _ updates: [MusicTrackUpdate],
        onAttempt: @escaping WriteAttemptHook
    ) async throws {
        batchCalls.append(updates)
        for update in updates {
            apply(
                property: update.property,
                value: update.value,
                databaseID: update.databaseID.rawValue
            )
        }
        try await onAttempt()
    }

    func storedTrack(id: String) -> Track? {
        tracks[id]
    }

    private func apply(property: MusicTrackProperty, value: String, databaseID: String) {
        guard var track = tracks[databaseID] else { return }
        switch property {
        case .genre:
            track.genre = value
        case .year:
            track.year = Int(value)
        case .name, .album, .artist, .albumArtist:
            break
        }
        tracks[databaseID] = track
    }
}
