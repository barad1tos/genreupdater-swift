import Foundation
import Testing
@testable import Core

// MARK: - Year Scoring Parity Tests

@Suite("Year Scoring Parity — Python reference fixtures")
struct YearScoringParityTests {
    // The Python fixtures score 2027 as a future year relative to 2026 UTC.
    private let fixtureDecisionDate = Date(timeIntervalSince1970: 1_767_225_600)
    let scorer: YearScorer

    init() throws {
        let config = try FixtureHelpers.loadPythonScoringConfig()
        scorer = YearScorer(config: config)
    }

    // MARK: - Individual Scoring

    @Test("Individual release scoring matches Python")
    func individualScoring() throws {
        let fixtures: [ScoringFixtureCase] = try loadScoringFixtures().filter { !$0.isRanking }

        for fixture in fixtures {
            let release = try #require(fixture.release, "Missing release in \(fixture.id)")
            let expected = try #require(fixture.expected, "Missing expected in \(fixture.id)")
            let result = score(release, for: fixture.query)

            #expect(
                result.totalScore == expected.totalScore,
                "[\(fixture.id)] totalScore: got \(result.totalScore), expected \(expected.totalScore)"
            )
        }
    }

    // MARK: - Ranking

    @Test("Candidate ranking order matches Python")
    func rankingOrder() throws {
        let fixtures: [ScoringFixtureCase] = try loadScoringFixtures().filter(\.isRanking)

        for fixture in fixtures {
            let candidates = try #require(fixture.candidates, "Missing candidates in \(fixture.id)")
            let expectedRanking = try #require(
                fixture.expectedRanking, "Missing expectedRanking in \(fixture.id)"
            )

            var scored: [(id: String, score: Int)] = []
            for candidateFixture in candidates {
                let result = score(candidateFixture.release, for: fixture.query)
                scored.append((id: candidateFixture.release.source, score: result.totalScore))
            }

            // Sort descending by score (same as Python)
            let actualRanking = scored
                .sorted { $0.score > $1.score }
                .map(\.id)

            #expect(
                actualRanking == expectedRanking,
                "[\(fixture.id)] ranking mismatch"
            )
        }
    }

    private func score(_ release: ReleaseFixture, for query: QueryFixture) -> ScoredRelease {
        let period = (start: query.artistPeriodStart, end: query.artistPeriodEnd)

        return scorer.scoreRelease(
            release.toCandidate(),
            queryArtist: query.artist,
            queryAlbum: query.album,
            artistActivityPeriod: period.start == nil && period.end == nil ? nil : period,
            artistCountry: query.artistRegion,
            decisionDate: fixtureDecisionDate
        )
    }
}

private func loadScoringFixtures() throws -> [ScoringFixtureCase] {
    try FixtureLoader.load("year_scoring_reference")
}
