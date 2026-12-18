import XCTest
@testable import ScrollStitchCore

private let annualRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Holidays")
private func annualBytes(year: Int = 2026) throws -> Data {
    try Data(contentsOf: annualRoot.appendingPathComponent("\(year).v1.json"))
}
private func date(_ key: String, _ hour: Int = 0, _ minute: Int = 0) -> Date {
    WorkdayClock.parse(key, hour: hour, minute: minute)!
}
private func temporaryRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("workday-\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

final class WorkdayCalendarTests: XCTestCase {
    func testAll2026DaysAgainstIndependentOfficialOracle() throws {
        let dataset = try HolidayDataset.decode(annualBytes())
        var rest = Set<String>()
        for (month, first, last) in [(1,1,3),(2,15,23),(4,4,6),(5,1,5),(6,19,21),(9,25,27),(10,1,7)] {
            for day in first...last { rest.insert(String(format: "2026-%02d-%02d", month, day)) }
        }
        let makeup: Set<String> = ["2026-01-04","2026-02-14","2026-02-28","2026-05-09","2026-09-20","2026-10-10"]
        XCTAssertEqual(rest.count, 33)
        for offset in 0..<365 {
            let day = WorkdayClock.day(offset, after: date("2026-01-01"))
            let key = WorkdayClock.key(day)
            let weekday = WorkdayClock.calendar.component(.weekday, from: day)
            let expected = makeup.contains(key) || (!rest.contains(key) && (2...6).contains(weekday))
            let actual = WorkdayPlanner.decision(day: day, rule: .init(), datasets: [2026: dataset])
            XCTAssertEqual(actual.shouldRing, expected, key)
            if makeup.contains(key) { XCTAssertEqual(actual.kind, .makeup, key) }
            if rest.contains(key) { XCTAssertEqual(actual.kind, .holiday, key) }
        }
    }
    func testMissingYearDoesNotInventWorkdaysAndManualChoiceWins() throws {
        var rule = WorkdayAlarmRule()
        let unknown = date("2027-01-04")
        XCTAssertNil(WorkdayPlanner.decision(day: unknown, rule: rule, datasets: [:]).shouldRing)
        rule.exceptions["2027-01-04"] = true
        XCTAssertEqual(WorkdayPlanner.decision(day: unknown, rule: rule, datasets: [:]).kind, .customOn)
        rule.exceptions["2027-01-04"] = false
        XCTAssertEqual(WorkdayPlanner.decision(day: unknown, rule: rule, datasets: [:]).shouldRing, false)
        rule.exceptions = [:]; rule.mode = .everyday
        XCTAssertEqual(WorkdayPlanner.decision(day: unknown, rule: rule, datasets: [:]).shouldRing, true)
        rule.mode = .weekly; rule.weekdays = [1]
        XCTAssertEqual(WorkdayPlanner.decision(day: unknown, rule: rule, datasets: [:]).shouldRing, false)
    }
    func testPlannerBoundsSortAndNeverReplaysPastTime() throws {
        let rule = WorkdayAlarmRule(hour: 7, minute: 30, mode: .everyday)
        let result = try WorkdayPlanner.plan(rules: [rule], datasets: [:], now: date("2026-10-21", 7, 30))
        XCTAssertEqual(result.occurrences.count, 64)
        XCTAssertEqual(result.occurrences.first?.day, "2026-10-22")
        XCTAssertTrue(result.budgetReached)
        XCTAssertTrue(result.missingYears.isEmpty)
        XCTAssertEqual(result.occurrences.map(\.date), result.occurrences.map(\.date).sorted())
        XCTAssertEqual(Set(result.occurrences.map(\.id)).count, 64)
        let again = try WorkdayPlanner.plan(rules: [rule], datasets: [:], now: date("2026-10-21", 7, 31))
        XCTAssertEqual(result.occurrences, again.occurrences)
    }

    func testOneTimePinsTheNextBeijingDateAndIgnoresRecurringExceptions() throws {
        let before = date("2026-12-31", 7, 29)
        let exact = date("2026-12-31", 7, 30)
        let draft = WorkdayAlarmRule(mode: .once, exceptions: ["2026-12-31": false, "2027-01-01": true])
        XCTAssertThrowsError(try draft.validate())
        let today = draft.preparedForSave(previous: nil, now: before)
        let plan = try WorkdayPlanner.plan(rules: [today], datasets: [:], now: before)
        XCTAssertEqual(today.onceOn, "2026-12-31")
        XCTAssertEqual(plan.occurrences.map(\.date), [exact])
        XCTAssertTrue(plan.missingYears.isEmpty)
        XCTAssertFalse(plan.budgetReached)
        let later = try WorkdayPlanner.plan(rules: [today], datasets: [:], now: exact)
        XCTAssertTrue(later.occurrences.isEmpty)

        let tomorrow = draft.preparedForSave(previous: nil, now: exact)
        XCTAssertEqual(tomorrow.onceOn, "2027-01-01")
        XCTAssertEqual(tomorrow.oneTimeFireDate, date("2027-01-01", 7, 30))
        var renamed = tomorrow
        renamed.label = "出门"
        XCTAssertEqual(renamed.preparedForSave(previous: tomorrow, now: date("2027-01-01", 8)).onceOn, tomorrow.onceOn)
        XCTAssertNoThrow(try WorkdayPlanner.plan(rules: [today, .init(mode: .everyday)], datasets: [:], now: exact))
    }

    func testWeeklyAndEverydayCoverClockRepeatChoices() throws {
        let now = date("2026-12-07")
        let selections: [Set<Int>] = [[1, 7], [2, 4, 6], [1, 2, 3, 4, 5, 6, 7]]
        for weekdays in selections {
            let rule = WorkdayAlarmRule(mode: .weekly, weekdays: weekdays)
            let dates = try WorkdayPlanner.plan(rules: [rule], datasets: [:], now: now, horizon: 7).occurrences.map(\.date)
            XCTAssertEqual(dates.count, weekdays.count)
            XCTAssertEqual(Set(dates.map { WorkdayClock.calendar.component(.weekday, from: $0) }), weekdays)
        }
        let everyday = try WorkdayPlanner.plan(rules: [.init(mode: .everyday)], datasets: [:], now: now, horizon: 7)
        XCTAssertEqual(everyday.occurrences.count, 7)
    }

    func testReadsExistingRuleWithoutOneTimeDate() throws {
        let legacy = #"{"id":"b760ce57-3fb8-4179-9029-ef6135d9d136","hour":9,"minute":0,"label":"起床","enabled":true,"mode":"weekly","weekdays":[1],"exceptions":{}}"#
        let rule = try JSONDecoder().decode(WorkdayAlarmRule.self, from: Data(legacy.utf8))
        XCTAssertEqual(rule.mode, .weekly)
        XCTAssertNil(rule.onceOn)
        XCTAssertNoThrow(try rule.validate())
    }
    func testCrossYearStopsAtVerifiedCoverage() throws {
        let data = try HolidayDataset.decode(annualBytes())
        let result = try WorkdayPlanner.plan(rules: [.init()], datasets: [2026: data], now: date("2026-12-30"))
        XCTAssertEqual(result.occurrences.map(\.day), ["2026-12-30", "2026-12-31"])
        XCTAssertEqual(result.missingYears, [2027])
    }
    func testBundled2027CoverageSchedulesMakeupAndSkipsRestDates() throws {
        let current = try HolidayDataset.decode(annualBytes())
        let next = try HolidayDataset.decode(Data(contentsOf: annualRoot.appendingPathComponent("2027.v1.json")))
        let plan = try WorkdayPlanner.plan(rules: [.init()], datasets: [2026: current, 2027: next], now: date("2026-12-30"))
        let days = Set(plan.occurrences.map(\.day))
        XCTAssertEqual(plan.occurrences.last?.day, "2027-12-31")
        XCTAssertGreaterThan(plan.occurrences.count, 64)
        XCTAssertTrue(plan.missingYears.isEmpty)
        XCTAssertTrue(days.isSuperset(of: ["2026-12-31", "2027-01-04", "2027-01-31", "2027-02-14"]))
        XCTAssertTrue(days.isDisjoint(with: ["2027-01-01", "2027-02-05", "2027-02-13"]))
    }

    func testAnnualCoverageDoesNotJumpAcrossAMissingYear() throws {
        let current = try HolidayDataset.decode(annualBytes())
        let later = HolidayDataset(year: 2028, revision: 1, source: current.source, overrides: [])
        let plan = try WorkdayPlanner.plan(rules: [.init()], datasets: [2026: current, 2028: later],
                                           now: date("2026-01-01"))
        XCTAssertEqual(plan.occurrences.last?.day, "2026-12-31")
        XCTAssertEqual(plan.missingYears, [2027])
        XCTAssertFalse(plan.budgetReached)
    }

    func testDateParsingAndBeijingTimeAreStrict() {
        for invalid in ["2026-02-29", "2026-02-30", "2026-13-01", "2026-2-01", "2026-00-00", "2026-01-01Z", "２０２６-01-01"] {
            XCTAssertNil(WorkdayClock.parse(invalid), invalid)
        }
        XCTAssertNotNil(WorkdayClock.parse("2028-02-29"))
        let instant = date("2026-01-01", 7, 30)
        XCTAssertEqual(ISO8601DateFormatter().string(from: instant), "2025-12-31T23:30:00Z")
    }
    func testPersonalHolidayOverrideAndDuplicateTimeValidation() throws {
        let dataset = try HolidayDataset.decode(annualBytes())
        var rule = WorkdayAlarmRule(exceptions: ["2026-10-01": true, "2026-10-10": false])
        XCTAssertEqual(WorkdayPlanner.decision(day: date("2026-10-01"), rule: rule, datasets: [2026: dataset]).shouldRing, true)
        XCTAssertEqual(WorkdayPlanner.decision(day: date("2026-10-10"), rule: rule, datasets: [2026: dataset]).shouldRing, false)
        XCTAssertThrowsError(try WorkdayPlanner.plan(rules: [rule, .init()], datasets: [:], now: date("2026-01-01")))
        rule.enabled = false
        XCTAssertNoThrow(try WorkdayPlanner.plan(rules: [rule, .init()], datasets: [:], now: date("2026-01-01")))
        XCTAssertThrowsError(try WorkdayAlarmRule(mode: .weekly, weekdays: []).validate())
    }
    func testAnnualFilesRejectDuplicatesWrongSourceAndInvalidSchema() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: annualBytes()) as? [String: Any])
        var overrides = try XCTUnwrap(object["overrides"] as? [[String: Any]])
        overrides.append(overrides[0]); object["overrides"] = overrides
        XCTAssertThrowsError(try HolidayDataset.decode(JSONSerialization.data(withJSONObject: object)))
        object = try XCTUnwrap(JSONSerialization.jsonObject(with: annualBytes()) as? [String: Any])
        object["schemaVersion"] = 2
        XCTAssertThrowsError(try HolidayDataset.decode(JSONSerialization.data(withJSONObject: object)))
        object["schemaVersion"] = 1
        object["source"] = ["title":"Bad","url":"https://gov.cn.evil.example/","publishedAt":"2025-11-04"]
        XCTAssertThrowsError(try HolidayDataset.decode(JSONSerialization.data(withJSONObject: object)))
    }
    func testIndexRejectsTraversalDuplicateYearsAndOversize() throws {
        let bad = HolidayIndex(years: [.init(year: 2026, revision: 1, file: "../secret.json", sha256: String(repeating: "a", count: 64))])
        XCTAssertThrowsError(try HolidayIndex.decode(JSONEncoder().encode(bad)))
        let entry = HolidayIndex.Entry(year: 2026, revision: 1, file: "2026.v1.json", sha256: String(repeating: "a", count: 64))
        XCTAssertThrowsError(try HolidayIndex.decode(JSONEncoder().encode(HolidayIndex(years: [entry, entry]))))
        XCTAssertThrowsError(try HolidayIndex.decode(Data(repeating: 32, count: 65537)))
    }
}

private actor TestHolidayTransport: HolidayTransport {
    var files: [URL: Data]
    var calls: [URL] = []
    init(files: [URL: Data]) { self.files = files }
    func fetch(_ url: URL, maximumBytes: Int) async throws -> Data {
        calls.append(url)
        guard let raw = files[url] else { throw WorkdayError.network("离线") }
        return raw
    }
    func replace(_ files: [URL: Data]) { self.files = files }
}

@MainActor
final class WorkdayStoreTests: XCTestCase {
    private let endpoint = WorkdayHolidayStore.endpoint
    private func bundle() -> [URL] { [annualRoot.appendingPathComponent("2026.v1.json")] }
    private func update(revision: Int = 2, year: Int = 2026) throws -> (URL, Data, Data) {
        let original = try HolidayDataset.decode(annualBytes())
        let dataset = HolidayDataset(year: year, revision: revision, source: original.source,
                                     overrides: year == 2026 ? original.overrides : [])
        let bytes = try JSONEncoder().encode(dataset)
        let file = "\(year).v\(revision).json"
        let index = HolidayIndex(years: [.init(year: year, revision: revision, file: file, sha256: WorkdayClock.digest(bytes))])
        return (endpoint.deletingLastPathComponent().appendingPathComponent(file), bytes, try JSONEncoder().encode(index))
    }
    func testDownloadedRevisionSurvivesOfflineRestartAndNewerBundleWins() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (url, bytes, index) = try update()
        let transport = TestHolidayTransport(files: [endpoint:index, url:bytes])
        let store = try WorkdayHolidayStore(bundleFiles: bundle(), cacheURL: root.appendingPathComponent("cache"), transport: transport)
        XCTAssertFalse(try XCTUnwrap(store.years[2026]).downloaded)
        let count = try await store.refresh(now: date("2026-10-21"))
        XCTAssertEqual(count, 1)
        let offline = try WorkdayHolidayStore(bundleFiles: bundle(), cacheURL: root.appendingPathComponent("cache"),
                                              transport: TestHolidayTransport(files: [:]))
        XCTAssertEqual(offline.years[2026]?.dataset.revision, 2)
        XCTAssertTrue(try XCTUnwrap(offline.years[2026]).downloaded)
        do { try await offline.refresh(); XCTFail("offline must fail") } catch {}
        XCTAssertEqual(offline.years[2026]?.dataset.revision, 2)
        let (_, newer, _) = try update(revision: 3)
        let bundled = root.appendingPathComponent("2026.v3.json"); try newer.write(to: bundled)
        let upgraded = try WorkdayHolidayStore(bundleFiles: [bundled], cacheURL: root.appendingPathComponent("cache"))
        XCTAssertEqual(upgraded.years[2026]?.dataset.revision, 3)
        XCTAssertFalse(try XCTUnwrap(upgraded.years[2026]).downloaded)
    }
    func testBadHashAndMissingFileDoNotReplaceGoodCache() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("cache")
        let (url, bytes, index) = try update()
        let transport = TestHolidayTransport(files: [endpoint:index, url:bytes])
        let store = try WorkdayHolidayStore(bundleFiles: bundle(), cacheURL: file, transport: transport)
        try await store.refresh()
        let saved = try Data(contentsOf: file)
        let (nextURL, _, nextIndex) = try update(revision: 3)
        await transport.replace([endpoint:nextIndex, nextURL:Data("corrupted".utf8)])
        do { try await store.refresh(); XCTFail("hash must fail") } catch {}
        XCTAssertEqual(store.years[2026]?.dataset.revision, 2)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        await transport.replace([endpoint:nextIndex])
        do { try await store.refresh(); XCTFail("missing file must fail") } catch {}
        XCTAssertEqual(try Data(contentsOf: file), saved)
    }
    func testLowerRevisionAndUnchangedIndexDoNotRedownload() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (url, bytes, index) = try update()
        let transport = TestHolidayTransport(files: [endpoint:index, url:bytes])
        let store = try WorkdayHolidayStore(bundleFiles: bundle(), cacheURL: root.appendingPathComponent("cache"), transport: transport)
        try await store.refresh()
        let again = try await store.refresh()
        XCTAssertEqual(again, 0)
        let calls = await transport.calls
        XCTAssertEqual(calls.filter { $0 == url }.count, 1)
        let bundledBytes = try annualBytes()
        let older = HolidayIndex(years: [.init(year: 2026, revision: 1, file: "2026.v1.json",
            sha256: WorkdayClock.digest(bundledBytes))])
        await transport.replace([endpoint: try JSONEncoder().encode(older)])
        try await store.refresh()
        XCTAssertEqual(store.years[2026]?.dataset.revision, 2)
    }
    func testAtomicMultiYearUpdateKeepsOldDataIfSecondFileFails() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (url, bytes, _) = try update()
        let (_, future, _) = try update(revision: 1, year: 2027)
        let index = HolidayIndex(years: [
            .init(year: 2026, revision: 2, file: "2026.v2.json", sha256: WorkdayClock.digest(bytes)),
            .init(year: 2027, revision: 1, file: "2027.v1.json", sha256: WorkdayClock.digest(future))
        ])
        let transport = TestHolidayTransport(files: [endpoint:try JSONEncoder().encode(index), url:bytes])
        let cache = root.appendingPathComponent("cache")
        let store = try WorkdayHolidayStore(bundleFiles: bundle(), cacheURL: cache, transport: transport)
        do { try await store.refresh(); XCTFail("second file missing") } catch {}
        XCTAssertEqual(store.years[2026]?.dataset.revision, 1)
        XCTAssertNil(store.years[2027])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }
    func testCorruptCacheFallsBackWithoutDeletingItAndRejectsSameVersionRewrite() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("cache"), damaged = Data("{incomplete".utf8)
        try damaged.write(to: file)
        let (_, _, rewriteIndex) = try update(revision: 1) // Different serialization of the same version is still immutable.
        let store = try WorkdayHolidayStore(bundleFiles: bundle(), cacheURL: file,
                                            transport: TestHolidayTransport(files: [endpoint:rewriteIndex]))
        XCTAssertEqual(store.years[2026]?.dataset.revision, 1)
        XCTAssertNotNil(store.warning)
        do { try await store.refresh(); XCTFail("same version changed") } catch {}
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }
}

@MainActor
private final class TestAlarmSystem: WorkdayAlarmSystem {
    var authorization: WorkdayAlarmAuthorization = .authorized
    var readRequiresAuthorization = false
    var answer: WorkdayAlarmAuthorization = .authorized
    var stored: [UUID: WorkdaySystemAlarm] = [:]
    var scheduleCalls = 0, requests = 0, cancelCalls = 0, readCalls = 0
    var attempted: [WorkdayAlarmOccurrence] = []
    var capacity = 1000
    var failCancel = false, failRead = false, throwAfterWrite = false
    var beforeAuthorization: (() throws -> Void)?
    var beforeSchedule: (() throws -> Void)?
    var failReadAfterCancel = false
    func requestAuthorization() async throws -> WorkdayAlarmAuthorization {
        requests += 1
        try beforeAuthorization?()
        authorization = answer
        return answer
    }
    func alarms() throws -> [WorkdaySystemAlarm] {
        readCalls += 1
        if failRead || (readRequiresAuthorization && authorization != .authorized) {
            throw WorkdayError.scheduling("read error")
        }
        return Array(stored.values)
    }
    func schedule(_ occurrence: WorkdayAlarmOccurrence) async throws {
        try beforeSchedule?()
        scheduleCalls += 1
        attempted.append(occurrence)
        guard stored.count < capacity else { throw WorkdayAlarmSystemError.capacityReached }
        stored[occurrence.id] = WorkdaySystemAlarm(id: occurrence.id)
        if throwAfterWrite { throw WorkdayError.scheduling("uncertain write") }
    }
    func cancel(_ id: UUID) throws {
        cancelCalls += 1
        if failCancel { throw WorkdayError.scheduling("cancel error") }
        stored.removeValue(forKey: id)
        if failReadAfterCancel { failRead = true }
    }
}

@MainActor
final class WorkdayEngineTests: XCTestCase {
    private func saturatedEngine(file: URL, system: TestAlarmSystem) throws -> WorkdayAlarmEngine {
        var state = WorkdayAlarmEngine.State()
        var rule = WorkdayAlarmRule(hour: 9, mode: .everyday)
        for revision in 0..<16 {
            rule.label = "名称 \(revision)"
            state.owned += try WorkdayPlanner.plan(rules: [rule], datasets: [:], now: date("2026-11-20")).occurrences
        }
        state.rules = [rule]
        XCTAssertEqual(state.owned.count, 1024)
        try WorkdayPersistence.write(state, to: file)
        return try WorkdayAlarmEngine(file: file, system: system)
    }

    func testFullJournalRecoversAcrossDayAndRestartWithoutDuplicateSchedules() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let engine = try saturatedEngine(file: file, system: system)
        let peakBytes = try Data(contentsOf: file).count
        let tomorrow = date("2026-11-21")
        let desired = try WorkdayPlanner.plan(rules: engine.state.rules, datasets: [:], now: tomorrow).occurrences
        let desiredIDs = Set(desired.map(\.id))
        let oldID = try XCTUnwrap(engine.state.owned.first { !desiredIDs.contains($0.id) }?.id)
        let foreignID = UUID()
        system.stored[oldID] = WorkdaySystemAlarm(id: oldID)
        system.stored[foreignID] = WorkdaySystemAlarm(id: foreignID)
        system.failRead = false
        let readsBefore = system.readCalls
        let restored = try WorkdayAlarmEngine(file: file, system: system)
        var preparedStateBytes = 0
        system.beforeSchedule = {
            let savedBytes = try Data(contentsOf: file)
            preparedStateBytes = max(preparedStateBytes, savedBytes.count)
            let saved = try JSONDecoder().decode(WorkdayAlarmEngine.State.self, from: savedBytes)
            XCTAssertTrue(desiredIDs.isSubset(of: Set(saved.owned.map(\.id))))
        }
        let report = try await restored.reconcile(datasets: [:], now: tomorrow)
        XCTAssertEqual(Set(report.confirmed.map(\.id)), desiredIDs)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(system.readCalls - readsBefore, 2)
        XCTAssertEqual(system.scheduleCalls, 64)
        XCTAssertEqual(system.cancelCalls, 1)
        XCTAssertEqual(Set(system.stored.keys), desiredIDs.union([foreignID]))
        XCTAssertEqual(Set(restored.state.owned.map(\.id)), desiredIDs)
        let recoveryWriteBytes = preparedStateBytes + (try Data(contentsOf: file).count)

        let writesBeforeRetry = system.scheduleCalls
        _ = try await restored.reconcile(datasets: [:], now: tomorrow)
        let restarted = try WorkdayAlarmEngine(file: file, system: system)
        _ = try await restarted.reconcile(datasets: [:], now: tomorrow)
        XCTAssertEqual(system.scheduleCalls, 64)
        XCTAssertEqual(Set(restarted.state.owned.map(\.id)), desiredIDs)
        XCTAssertNotNil(system.stored[foreignID])
        if let metricsPath = ProcessInfo.processInfo.environment["HARNESS_METRICS_FILE"] {
            let metrics: [String: Any] = [
                "workload": ["historical_owners": 1024, "future_alarms": 64, "reconciliations": 3],
                "measurements": [
                    "system.reads": ["value": system.readCalls - readsBefore, "unit": "calls"],
                    "recovery.write_bytes": ["value": recoveryWriteBytes, "unit": "bytes"],
                    "retry.schedules": ["value": system.scheduleCalls - writesBeforeRetry, "unit": "calls"],
                    "system.operations": ["value": system.readCalls - readsBefore + system.scheduleCalls + system.cancelCalls, "unit": "calls"],
                    "journal.peak_bytes": ["value": peakBytes, "unit": "bytes"],
                    "journal.retained_owners": ["value": restarted.state.owned.count, "unit": "records"]
                ]
            ]
            try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys])
                .write(to: URL(fileURLWithPath: metricsPath), options: .atomic)
        }
    }

    func testFullJournalPreservesUnconfirmedOwnershipWhenSystemStillCannotBeRead() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        _ = try saturatedEngine(file: file, system: system)
        system.failRead = true
        let saved = try Data(contentsOf: file)
        let restored = try WorkdayAlarmEngine(file: file, system: system)
        let report = try await restored.reconcile(datasets: [:], now: date("2026-11-21"))
        XCTAssertTrue(report.confirmed.isEmpty)
        XCTAssertFalse(report.issues.isEmpty)
        let prior = try JSONDecoder().decode(WorkdayAlarmEngine.State.self, from: saved)
        let persisted = try WorkdayAlarmEngine(file: file, system: system)
        XCTAssertEqual(persisted.state.owned, prior.owned)
        XCTAssertEqual(restored.state.owned.count, 1024)
        XCTAssertEqual(system.scheduleCalls, 0)
        XCTAssertEqual(system.cancelCalls, 0)
    }

    func testFullJournalReusesConfirmedCancellationsForReplacementInSameRefresh() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let engine = try saturatedEngine(file: file, system: system)
        for item in engine.state.owned { system.stored[item.id] = .init(id: item.id) }
        var edited = try XCTUnwrap(engine.state.rules.first)
        edited.hour = 8
        let now = date("2026-11-20")
        let desired = try WorkdayPlanner.plan(rules: [edited], datasets: [:], now: now).occurrences
        system.beforeSchedule = {
            guard system.scheduleCalls == 0 else { return }
            let persisted = try WorkdayAlarmEngine(file: file, system: system)
            XCTAssertEqual(persisted.state.owned, desired)
        }
        let report = try await engine.reconcile(rules: [edited], datasets: [:], now: now)
        XCTAssertEqual(system.cancelCalls, 1024)
        XCTAssertEqual(system.scheduleCalls, desired.count)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(report.confirmed.map(\.id), desired.map(\.id))
        XCTAssertEqual(report.unconfirmedCount, 0)
        XCTAssertEqual(engine.state.owned.count, desired.count)
    }

    func testFullJournalRetainsOwnershipIfCancellationReadbackFails() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let engine = try saturatedEngine(file: file, system: system)
        let original = engine.state.owned
        for item in original { system.stored[item.id] = .init(id: item.id) }
        var edited = try XCTUnwrap(engine.state.rules.first)
        edited.hour = 8
        system.failReadAfterCancel = true
        let report = try await engine.reconcile(rules: [edited], datasets: [:], now: date("2026-11-20"))
        XCTAssertFalse(report.issues.isEmpty)
        XCTAssertEqual(system.scheduleCalls, 0)
        let restarted = try WorkdayAlarmEngine(file: file, system: system)
        XCTAssertEqual(restarted.state.owned, original)
        XCTAssertEqual(restarted.state.rules, [edited])
    }

    func testFullJournalDoesNotEvictOwnershipThatIsStillPresentInSystem() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let rules = (7...14).map { WorkdayAlarmRule(hour: $0) }
        let datasets = [2026: try HolidayDataset.decode(annualBytes())]
        let now = date("2026-01-01")
        let plan = try WorkdayPlanner.plan(rules: rules, datasets: datasets, now: now)
        let confirmed = Array(plan.occurrences.prefix(1024))
        var state = WorkdayAlarmEngine.State()
        state.rules = rules
        state.owned = confirmed
        try WorkdayPersistence.write(state, to: file)
        let engine = try WorkdayAlarmEngine(file: file, system: system)
        for occurrence in confirmed { system.stored[occurrence.id] = WorkdaySystemAlarm(id: occurrence.id) }
        let readsBefore = system.readCalls
        let report = try await engine.reconcile(datasets: datasets, now: now)
        XCTAssertEqual(report.confirmed, confirmed)
        XCTAssertGreaterThan(report.unconfirmedCount, 0)
        XCTAssertFalse(report.issues.isEmpty)
        XCTAssertFalse(report.capacityReached)
        XCTAssertEqual(system.readCalls - readsBefore, 2)
        XCTAssertEqual(engine.state.owned, confirmed)
        XCTAssertEqual(system.stored.count, 1024)
        XCTAssertEqual(system.scheduleCalls, 0)
        XCTAssertEqual(system.cancelCalls, 0)
    }
    func testDownloadedCorrectionReconcilesBothDayKindsAndSurvivesOfflineRestart() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try HolidayDataset.decode(annualBytes())
        // Test-only correction: swap an existing makeup day and a holiday.
        // Never publish these synthetic dates to the production endpoint.
        let changed = HolidayDataset(year: 2026, revision: 2, source: original.source,
            overrides: original.overrides.filter { !["2026-09-20", "2026-10-01"].contains($0.date) } + [
                .init(date: "2026-09-20", kind: .rest, name: "测试休息日"),
                .init(date: "2026-10-01", kind: .work, name: "测试工作日")])
        let bytes = try JSONEncoder().encode(changed)
        let index = HolidayIndex(years: [.init(year: 2026, revision: 2, file: "2026.v2.json",
                                              sha256: WorkdayClock.digest(bytes))])
        let endpoint = WorkdayHolidayStore.endpoint
        let transport = TestHolidayTransport(files: [endpoint: try JSONEncoder().encode(index),
            endpoint.deletingLastPathComponent().appendingPathComponent("2026.v2.json"): bytes])
        let bundle = [annualRoot.appendingPathComponent("2026.v1.json")]
        let cache = root.appendingPathComponent("calendar"), state = root.appendingPathComponent("alarms")
        let catalog = try WorkdayHolidayStore(bundleFiles: bundle, cacheURL: cache, transport: transport)
        let system = TestAlarmSystem(), now = date("2026-09-20")
        let engine = try WorkdayAlarmEngine(file: state, system: system)
        let before = try await engine.reconcile(rules: [.init()], datasets: catalog.years.mapValues(\.dataset), now: now)
        let removed = try XCTUnwrap(before.confirmed.first(where: { $0.day == "2026-09-20" }))
        XCTAssertFalse(before.confirmed.contains(where: { $0.day == "2026-10-01" }))
        try await catalog.refresh(now: now)
        let after = try await engine.reconcile(datasets: catalog.years.mapValues(\.dataset), now: now)
        XCTAssertNil(system.stored[removed.id])
        XCTAssertFalse(after.confirmed.contains(where: { $0.day == "2026-09-20" }))
        let added = try XCTUnwrap(after.confirmed.first(where: { $0.day == "2026-10-01" }))
        XCTAssertNotNil(system.stored[added.id])
        await transport.replace([:])
        let offline = try WorkdayHolidayStore(bundleFiles: bundle, cacheURL: cache, transport: transport)
        do { try await offline.refresh(); XCTFail("Network is unavailable") } catch {}
        let restarted = try WorkdayAlarmEngine(file: state, system: system)
        let calls = system.scheduleCalls
        let recovered = try await restarted.reconcile(datasets: offline.years.mapValues(\.dataset), now: now)
        XCTAssertEqual(recovered.confirmed.map(\.id), after.confirmed.map(\.id))
        XCTAssertEqual(system.scheduleCalls, calls)
    }
    func testSaveReadbackRestartIdempotenceAndDisable() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state")
        let system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: file, system: system)
        var rule = WorkdayAlarmRule(mode: .everyday)
        system.beforeSchedule = {
            let saved = try JSONDecoder().decode(WorkdayAlarmEngine.State.self, from: Data(contentsOf: file))
            XCTAssertEqual(saved.rules, [rule])
            XCTAssertFalse(saved.owned.isEmpty, "intent must persist before writes")
        }
        let first = try await engine.reconcile(rules: [rule], datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(first.confirmed.count, 64)
        XCTAssertEqual(first.unconfirmedCount, 0)
        XCTAssertTrue(first.issues.isEmpty)
        system.beforeSchedule = nil
        let restarted = try WorkdayAlarmEngine(file: file, system: system)
        try await restarted.reconcile(datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(system.scheduleCalls, 64, "restart must not duplicate alarms")
        rule.enabled = false
        let disabled = try await restarted.reconcile(rules: [rule], datasets: [:], now: date("2026-10-21"))
        XCTAssertTrue(disabled.confirmed.isEmpty)
        XCTAssertTrue(system.stored.isEmpty)
        XCTAssertEqual(restarted.state.rules.first?.enabled, false)
    }
    func testFirstAuthorizationRereadsBeforeScheduling() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        system.authorization = .notDetermined
        system.readRequiresAuthorization = true
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let rule = WorkdayAlarmRule(mode: .everyday)
        let report = try await engine.reconcile(rules: [rule], datasets: [:], now: date("2026-10-21"),
            requestPermission: true)
        XCTAssertEqual(system.requests, 1)
        XCTAssertEqual(system.readCalls, 3)
        XCTAssertEqual(system.scheduleCalls, 64)
        XCTAssertEqual(report.confirmed.count, 64)
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testDeniedPermissionPersistsSettingsButReportsNoSuccess() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem(); system.authorization = .notDetermined; system.answer = .denied
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let result = try await engine.reconcile(rules: [.init(mode: .everyday)], datasets: [:],
                                               now: date("2026-10-21"), requestPermission: true)
        XCTAssertEqual(system.requests, 1)
        XCTAssertEqual(system.scheduleCalls, 0)
        XCTAssertTrue(result.confirmed.isEmpty)
        XCTAssertFalse(result.issues.isEmpty)
        XCTAssertEqual(engine.state.rules.count, 1)
    }
    func testPartialCapacityReportsOnlyActuallyScheduledAndRecovers() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem(); system.capacity = 3
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let result = try await engine.reconcile(rules: [.init(mode: .everyday)], datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(result.confirmed.map(\.day), ["2026-10-21","2026-10-22","2026-10-23"])
        XCTAssertEqual(result.unconfirmedCount, 61)
        XCTAssertTrue(result.capacityReached)
        XCTAssertTrue(result.issues.isEmpty)
        system.capacity = 100
        let recovered = try await engine.reconcile(datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(recovered.confirmed.count, 64)
        XCTAssertEqual(Set(recovered.confirmed.map(\.id)).count, system.stored.count)
    }

    func testAnnualCapacityKeepsSystemAlarmsAndRollsForwardAfterStop() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let datasets = [2026: try HolidayDataset.decode(annualBytes()),
                        2027: try HolidayDataset.decode(annualBytes(year: 2027))]
        let now = date("2026-12-07", 23, 58)
        system.capacity = 59
        let engine = try WorkdayAlarmEngine(file: file, system: system)
        let first = try await engine.reconcile(rules: [.init(hour: 9, minute: 0)], datasets: datasets, now: now)
        XCTAssertEqual(first.confirmed.count, 59)
        XCTAssertEqual(first.confirmed.last?.day, "2027-03-05")
        XCTAssertEqual(system.attempted.last?.day, "2027-03-08")
        XCTAssertEqual(system.scheduleCalls, 60)
        XCTAssertEqual(engine.state.owned, first.confirmed)
        XCTAssertTrue(first.capacityReached)
        XCTAssertTrue(first.issues.isEmpty)

        let restarted = try WorkdayAlarmEngine(file: file, system: system)
        let stopped = try XCTUnwrap(first.confirmed.first)
        system.stored[stopped.id] = nil
        try restarted.markCompleted(stopped.id)
        let rolled = try await restarted.reconcile(datasets: datasets, now: date("2026-12-08", 9, 1))
        XCTAssertEqual(rolled.confirmed.count, 59)
        XCTAssertEqual(rolled.confirmed.dropLast(), first.confirmed.dropFirst())
        XCTAssertEqual(rolled.confirmed.last?.day, "2027-03-08")
        XCTAssertEqual(system.scheduleCalls, 62)
        XCTAssertEqual(system.cancelCalls, 0)

        system.capacity = 1000
        let full = try await restarted.reconcile(datasets: datasets, now: date("2026-12-08", 9, 1))
        XCTAssertEqual(full.confirmed.last?.day, "2027-12-31")
        XCTAssertEqual(full.unconfirmedCount, 0)
        XCTAssertFalse(full.capacityReached)
        XCTAssertEqual(Set(full.confirmed.map(\.id)), Set(system.stored.keys))
        XCTAssertEqual(system.cancelCalls, 0)
    }

    func testCapacityDoesNotHideAnEarlierUnconfirmedAlarm() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        system.capacity = 2
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let datasets = [2026: try HolidayDataset.decode(annualBytes())]
        let now = date("2026-12-08")
        let workday = WorkdayAlarmRule(hour: 9, minute: 0)
        let old = try await engine.reconcile(rules: [workday], datasets: datasets, now: now)
        let once = WorkdayAlarmRule(hour: 8, minute: 0, mode: .once).preparedForSave(previous: nil, now: now)
        let refreshed = try await engine.reconcile(rules: [workday, once], datasets: datasets, now: now)
        XCTAssertEqual(refreshed.confirmed, old.confirmed)
        XCTAssertEqual(refreshed.earlierUnconfirmedCount, 1)
        XCTAssertEqual(system.attempted.last?.ruleID, once.id)
        XCTAssertEqual(system.cancelCalls, 0)
    }

    func testAnnualBatchSurvivesUncertainWriteAndFailedReadback() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let datasets = [2026: try HolidayDataset.decode(annualBytes())]
        let now = date("2026-01-01")
        let engine = try WorkdayAlarmEngine(file: file, system: system)
        system.beforeSchedule = {
            if system.scheduleCalls == 64 {
                let saved = try WorkdayAlarmEngine(file: file, system: system)
                XCTAssertEqual(saved.state.owned.count, 128)
                system.throwAfterWrite = true
                system.failRead = true
            }
        }
        let first = try await engine.reconcile(rules: [.init()], datasets: datasets, now: now)
        XCTAssertTrue(first.confirmed.isEmpty)
        XCTAssertFalse(first.issues.isEmpty)
        XCTAssertEqual(system.stored.count, 65)

        system.failRead = false
        system.throwAfterWrite = false
        system.beforeSchedule = nil
        let restarted = try WorkdayAlarmEngine(file: file, system: system)
        let recovered = try await restarted.reconcile(datasets: datasets, now: now)
        XCTAssertEqual(recovered.confirmed.last?.day, "2026-12-31")
        XCTAssertEqual(system.scheduleCalls, recovered.confirmed.count)
        XCTAssertEqual(Set(recovered.confirmed.map(\.id)), Set(system.stored.keys))
        XCTAssertEqual(recovered.unconfirmedCount, 0)
    }
    func testUncertainWriteIsReadBackAndNotDuplicatedOnRetry() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem(); system.throwAfterWrite = true
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let first = try await engine.reconcile(rules: [.init(mode: .everyday)], datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(first.confirmed.count, 1)
        system.throwAfterWrite = false
        let second = try await engine.reconcile(datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(second.confirmed.count, 64)
        XCTAssertEqual(system.scheduleCalls, 64)
    }
    func testFailedCancelPreventsConflictingReplacementsAndCanBeRetriedAfterDelete() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        var rule = WorkdayAlarmRule(mode: .everyday)
        try await engine.reconcile(rules: [rule], datasets: [:], now: date("2026-10-21"))
        system.failCancel = true; rule.hour = 8
        let changed = try await engine.reconcile(rules: [rule], datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(system.scheduleCalls, 64)
        XCTAssertEqual(changed.obsoleteCount, 64)
        XCTAssertTrue(changed.confirmed.isEmpty)
        let deleted = try await engine.reconcile(rules: [], datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(deleted.obsoleteCount, 64)
        XCTAssertTrue(engine.state.rules.isEmpty)
        system.failCancel = false
        let recovered = try await engine.reconcile(datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(recovered.obsoleteCount, 0)
        XCTAssertTrue(system.stored.isEmpty)
    }
    func testReadFailureDoesNotBlindlyScheduleAndCorruptSettingsArePreserved() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        system.failRead = true
        let engine = try WorkdayAlarmEngine(file: file, system: system)
        let report = try await engine.reconcile(rules: [.init(mode: .everyday)], datasets: [:], now: date("2026-10-21"))
        XCTAssertEqual(system.scheduleCalls, 0)
        XCTAssertTrue(report.confirmed.isEmpty)
        XCTAssertFalse(report.issues.isEmpty)
        let raw = Data("corrupt state".utf8); try raw.write(to: file)
        XCTAssertThrowsError(try WorkdayAlarmEngine(file: file, system: system))
        XCTAssertEqual(try Data(contentsOf: file), raw)
    }
    func testForegroundDoesNotStopRingingButUserDisableDoes() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        var rule = WorkdayAlarmRule(mode: .everyday)
        let first = try await engine.reconcile(rules: [rule], datasets: [:], now: date("2026-10-21"))
        let ringing = try XCTUnwrap(first.confirmed.first?.id)
        system.stored[ringing] = WorkdaySystemAlarm(id: ringing, ringing: true)
        try await engine.reconcile(datasets: [:], now: date("2026-10-21", 7, 31))
        XCTAssertNotNil(system.stored[ringing])
        rule.enabled = false
        try await engine.reconcile(rules: [rule], datasets: [:], now: date("2026-10-21", 7, 31))
        XCTAssertNil(system.stored[ringing])
    }
    func testAnnualRefreshKeepsDueSystemAlarmUntilItStopsOrItsRuleChanges() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        system.capacity = 2
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let datasets = [2026: try HolidayDataset.decode(annualBytes())]
        let rule = WorkdayAlarmRule(hour: 9, minute: 0)
        let initial = try await engine.reconcile(rules: [rule], datasets: datasets, now: date("2026-12-08"))
        let due = try XCTUnwrap(initial.confirmed.first)

        let atFireTime = try await engine.reconcile(datasets: datasets, now: due.date)
        XCTAssertNotNil(system.stored[due.id], "A refresh at fire time must leave the scheduled alarm for the daemon")
        XCTAssertEqual(system.cancelCalls, 0)
        XCTAssertTrue(atFireTime.capacityReached)
        XCTAssertFalse(atFireTime.confirmed.contains(due))

        var changed = rule
        changed.exceptions[due.day] = false
        let edited = try await engine.reconcile(rules: [changed], datasets: datasets, now: due.date)
        XCTAssertNil(system.stored[due.id], "An explicit change must still cancel that occurrence")
        XCTAssertEqual(system.cancelCalls, 1)
        XCTAssertEqual(edited.confirmed.count, 2)
    }

    func testStopCallbackReplenishesAndDoesNotRescheduleConsumedAlarm() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let first = try await engine.reconcile(rules: [.init(mode: .everyday)], datasets: [:], now: date("2026-10-21"))
        let id = try XCTUnwrap(first.confirmed.first?.id)
        try engine.markCompleted(id)
        let result = try await engine.reconcile(datasets: [:], now: date("2026-10-21", 7, 31))
        XCTAssertFalse(result.confirmed.map(\.id).contains(id))
        XCTAssertNil(system.stored[id])
        XCTAssertEqual(result.confirmed.count, 64)
    }

    func testOneTimeSurvivesRestartAndRearmsOnlyAfterExplicitlyEnabled() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let now = date("2026-12-07", 7, 29)
        let rule = WorkdayAlarmRule(mode: .once).preparedForSave(previous: nil, now: now)
        let engine = try WorkdayAlarmEngine(file: file, system: system)
        let first = try await engine.reconcile(rules: [rule], datasets: [:], now: now)
        XCTAssertEqual(first.confirmed.count, 1)
        let event = try XCTUnwrap(first.confirmed.first)
        let reopened = try WorkdayAlarmEngine(file: file, system: system)
        let again = try await reopened.reconcile(datasets: [:], now: now)
        XCTAssertEqual(again.confirmed, [event])
        XCTAssertEqual(system.scheduleCalls, 1)

        let after = date("2026-12-07", 7, 31)
        try reopened.markCompleted(event.id)
        let stopped = try WorkdayAlarmEngine(file: file, system: system)
        let saved = try XCTUnwrap(stopped.state.rules.first)
        XCTAssertFalse(saved.enabled)
        let stoppedReport = try await stopped.reconcile(datasets: [:], now: after)
        XCTAssertTrue(stoppedReport.confirmed.isEmpty)
        XCTAssertEqual(system.scheduleCalls, 1)

        var rearmed = saved
        rearmed.enabled = true
        rearmed = rearmed.preparedForSave(previous: saved, now: after)
        let next = try await stopped.reconcile(rules: [rearmed], datasets: [:], now: after)
        XCTAssertEqual(next.confirmed.map(\.date), [date("2026-12-08", 7, 30)])
        XCTAssertNotEqual(next.confirmed.first?.id, event.id)
        XCTAssertEqual(system.scheduleCalls, 2)
    }

    func testExpiredOneTimeKeepsRingingAndDisablesAfterSuccessfulReadback() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let now = date("2026-12-07", 7, 29), after = date("2026-12-07", 7, 31)
        let rule = WorkdayAlarmRule(mode: .once).preparedForSave(previous: nil, now: now)
        let report = try await engine.reconcile(rules: [rule], datasets: [:], now: now)
        let id = try XCTUnwrap(report.confirmed.first?.id)
        // At the due time the daemon can still report the scheduled ID without alerting.
        try await engine.reconcile(datasets: [:], now: date("2026-12-07", 7, 30))
        XCTAssertEqual(engine.state.rules.first?.enabled, true)
        XCTAssertEqual(system.cancelCalls, 0)

        system.stored[id] = WorkdaySystemAlarm(id: id, ringing: true)
        try await engine.reconcile(datasets: [:], now: after)
        XCTAssertEqual(engine.state.rules.first?.enabled, true)
        XCTAssertEqual(system.cancelCalls, 0)

        system.stored[id] = nil
        system.failRead = true
        try await engine.reconcile(datasets: [:], now: after)
        XCTAssertEqual(engine.state.rules.first?.enabled, true)
        system.failRead = false
        try await engine.reconcile(datasets: [:], now: after)
        XCTAssertEqual(engine.state.rules.first?.enabled, false)
        XCTAssertEqual(system.scheduleCalls, 1)
    }

    func testStopDuringFailedPermissionReadDoesNotRestoreOneTimeRule() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state"), system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: file, system: system)
        let now = date("2026-12-07", 7, 29), fire = date("2026-12-07", 7, 30)
        let rule = WorkdayAlarmRule(mode: .once).preparedForSave(previous: nil, now: now)
        let first = try await engine.reconcile(rules: [rule], datasets: [:], now: now)
        let id = try XCTUnwrap(first.confirmed.first?.id)
        system.authorization = .notDetermined
        system.failRead = true
        system.beforeAuthorization = {
            system.stored[id] = nil
            try engine.markCompleted(id)
        }
        defer { system.beforeAuthorization = nil }
        let weekly = WorkdayAlarmRule(hour: 8, mode: .weekly)
        let refreshed = try await engine.reconcile(rules: [rule, weekly], datasets: [:], now: fire, requestPermission: true)
        let saved = try WorkdayAlarmEngine(file: file, system: system)
        XCTAssertEqual(saved.state.rules.map(\.enabled), [false, true])
        XCTAssertEqual(system.requests, 1)
        XCTAssertEqual(system.scheduleCalls, 1)
        XCTAssertTrue(refreshed.confirmed.isEmpty)
    }

    func testStoppingOldOneTimeDoesNotDisableEditedTime() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        let now = date("2026-12-07", 7, 29), after = date("2026-12-07", 7, 31)
        let rule = WorkdayAlarmRule(mode: .once).preparedForSave(previous: nil, now: now)
        let report = try await engine.reconcile(rules: [rule], datasets: [:], now: now)
        let oldID = try XCTUnwrap(report.confirmed.first?.id)
        system.stored[oldID] = WorkdaySystemAlarm(id: oldID, ringing: true)
        var changed = rule
        changed.hour = 8
        changed = changed.preparedForSave(previous: rule, now: after)
        try await engine.reconcile(rules: [changed], datasets: [:], now: after)
        try engine.markCompleted(oldID)
        let checked = try await engine.reconcile(datasets: [:], now: after)
        XCTAssertEqual(engine.state.rules.first?.enabled, true)
        XCTAssertEqual(checked.confirmed.map(\.date), [date("2026-12-07", 8, 30)])
        XCTAssertEqual(system.scheduleCalls, 2)
    }
    func testActualBundledRulesAndPersonalChangeReachSystemReconciliation() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let dataset = try HolidayDataset.decode(annualBytes())
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        var rule = WorkdayAlarmRule()
        let first = try await engine.reconcile(rules: [rule], datasets: [2026: dataset], now: date("2026-09-20"))
        XCTAssertEqual(first.confirmed.first?.day, "2026-09-20", "Sunday makeup must ring")
        XCTAssertEqual(first.confirmed.first?.reason, "国庆节补班")
        XCTAssertFalse(first.confirmed.contains(where: { $0.day == "2026-10-01" }))
        let oldFirst = try XCTUnwrap(first.confirmed.first?.id)
        rule.exceptions["2026-09-20"] = false
        rule.exceptions["2026-10-01"] = true
        let changed = try await engine.reconcile(rules: [rule], datasets: [2026: dataset], now: date("2026-09-20"))
        XCTAssertNil(system.stored[oldFirst])
        XCTAssertTrue(changed.confirmed.contains(where: { $0.day == "2026-10-01" }))
        XCTAssertEqual(changed.confirmed.first?.day, "2026-09-21")
    }
    func testRevokedPermissionDoesNotDisplayExistingIDsAsConfirmedCoverage() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let engine = try WorkdayAlarmEngine(file: root.appendingPathComponent("state"), system: system)
        try await engine.reconcile(rules: [.init(mode: .everyday)], datasets: [:], now: date("2026-10-21"))
        system.authorization = .denied
        let result = try await engine.reconcile(datasets: [:], now: date("2026-10-21"))
        XCTAssertTrue(result.confirmed.isEmpty)
        XCTAssertEqual(result.unconfirmedCount, 64)
        XCTAssertFalse(result.issues.isEmpty)
    }
    func testPersistFailureDoesNotModifySystemAndUnownedAlarmIsNeverCancelled() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem(), external = UUID()
        system.stored[external] = WorkdaySystemAlarm(id: external)
        let parentFile = root.appendingPathComponent("parent")
        let engine = try WorkdayAlarmEngine(file: parentFile.appendingPathComponent("state"), system: system)
        try Data("not a directory".utf8).write(to: parentFile)
        do {
            try await engine.reconcile(rules: [.init(mode: .everyday)], datasets: [:], now: date("2026-10-21"))
            XCTFail("must fail before scheduling")
        } catch {}
        XCTAssertEqual(system.scheduleCalls, 0)
        XCTAssertEqual(system.cancelCalls, 0)
        XCTAssertNotNil(system.stored[external])
    }
    func testFailedReplacementClearsPreviouslyConfirmedReport() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let system = TestAlarmSystem()
        let parent = root.appendingPathComponent("alarms")
        let engine = try WorkdayAlarmEngine(file: parent.appendingPathComponent("state"), system: system)
        let rule = WorkdayAlarmRule(mode: .everyday)
        let now = date("2026-10-21")
        let initial = try await engine.reconcile(rules: [rule], datasets: [:], now: now)
        XCTAssertFalse(initial.confirmed.isEmpty)
        try FileManager.default.removeItem(at: parent)
        try Data("not a directory".utf8).write(to: parent)

        do {
            try await engine.reconcile(rules: [rule], datasets: [:], now: now)
            XCTFail("An unchanged rule must still report a persistence failure")
        } catch {}
        XCTAssertNil(engine.report)
        XCTAssertEqual(engine.state.rules, [rule])
        XCTAssertEqual(system.scheduleCalls, initial.confirmed.count)
    }
}
