import Foundation

public enum WorkdayAlarmAuthorization: Sendable { case notDetermined, authorized, denied }
public enum WorkdayAlarmSystemError: Error, Sendable { case capacityReached }

public struct WorkdaySystemAlarm: Sendable {
    public let id: UUID
    public let ringing: Bool
    public init(id: UUID, ringing: Bool = false) { self.id = id; self.ringing = ringing }
}

@MainActor
public protocol WorkdayAlarmSystem {
    var authorization: WorkdayAlarmAuthorization { get }
    func requestAuthorization() async throws -> WorkdayAlarmAuthorization
    func alarms() throws -> [WorkdaySystemAlarm]
    func schedule(_ occurrence: WorkdayAlarmOccurrence) async throws
    func cancel(_ id: UUID) throws
}

/// Desired settings and ownership are durable before calling AlarmKit. A crash
/// between schedule and readback can therefore be reconciled without duplicates.
@MainActor
public final class WorkdayAlarmEngine {
    private static let ownershipLimit = 1024
    private static let scheduleBatchSize = 64

    public struct State: Codable, Sendable {
        public var schemaVersion = 1
        public var rules: [WorkdayAlarmRule] = []
        public var automaticUpdates = true
        public var owned: [WorkdayAlarmOccurrence] = []
        public var completed: Set<UUID> = []
        public init() {}
    }
    public struct Report: Sendable {
        public let confirmed: [WorkdayAlarmOccurrence]
        public let missingYears: Set<Int>
        public let issues: [String]
        public let unconfirmedCount: Int
        public let earlierUnconfirmedCount: Int
        public let capacityReached: Bool
        public let obsoleteCount: Int
        public let checkedAt: Date
    }
    public private(set) var state: State
    public private(set) var isBusy = false
    public private(set) var report: Report?
    private let file: URL
    private let system: any WorkdayAlarmSystem
    public var authorization: WorkdayAlarmAuthorization { system.authorization }

    public init(file: URL, system: any WorkdayAlarmSystem) throws {
        self.file = file; self.system = system
        if FileManager.default.fileExists(atPath: file.path) {
            let raw = try Data(contentsOf: file)
            guard raw.count < 2 * 1024 * 1024 else { throw WorkdayError.scheduling("闹钟设置文件过大，未覆盖原文件。") }
            state = try JSONDecoder().decode(State.self, from: raw)
            guard state.schemaVersion == 1, state.rules.count <= 8, state.owned.count <= Self.ownershipLimit,
                  Set(state.rules.map(\.id)).count == state.rules.count,
                  Set(state.owned.map(\.id)).count == state.owned.count else {
                throw WorkdayError.scheduling("闹钟设置无法读取，原文件已保留。")
            }
            for rule in state.rules { try rule.validate() }
        } else { state = State() }
    }

    public func setAutomaticUpdates(_ enabled: Bool) throws {
        var next = state; next.automaticUpdates = enabled
        try WorkdayPersistence.write(next, to: file); state = next
    }

    public func markCompleted(_ id: UUID) throws {
        var next = state
        // Only our persisted events can be consumed by an intent.
        guard let occurrence = next.owned.first(where: { $0.id == id }) else { return }
        next.completed.insert(id)
        if let index = next.rules.firstIndex(where: { matchesOneTime(occurrence, rule: $0) }) {
            next.rules[index].enabled = false
        }
        try WorkdayPersistence.write(next, to: file); state = next
    }

    private func matchesOneTime(_ occurrence: WorkdayAlarmOccurrence?, rule: WorkdayAlarmRule) -> Bool {
        guard let occurrence else { return false }
        return occurrence.ruleID == rule.id && occurrence.date == rule.oneTimeFireDate
    }

    private func matchesDueOccurrence(_ occurrence: WorkdayAlarmOccurrence, rule: WorkdayAlarmRule,
                                      datasets: [Int: HolidayDataset], now: Date) -> Bool {
        guard occurrence.date <= now else { return false }
        if rule.mode == .once { return matchesOneTime(occurrence, rule: rule) }
        guard WorkdayClock.parse(occurrence.day, hour: rule.hour, minute: rule.minute) == occurrence.date else {
            return false
        }
        let choice = WorkdayPlanner.decision(day: occurrence.date, rule: rule, datasets: datasets)
        return choice.shouldRing == true &&
            WorkdayAlarmOccurrence(rule: rule, date: occurrence.date, reason: choice.reason).id == occurrence.id
    }

    private func reserveBatch(_ pending: ArraySlice<WorkdayAlarmOccurrence>,
                              in next: inout State) -> ArraySlice<WorkdayAlarmOccurrence> {
        let batch = pending.prefix(min(Self.scheduleBatchSize, Self.ownershipLimit - next.owned.count))
        next.owned.append(contentsOf: batch)
        return batch
    }

    @discardableResult
    public func reconcile(rules: [WorkdayAlarmRule]? = nil, datasets: [Int: HolidayDataset],
                          now: Date = Date(), requestPermission: Bool = false) async throws -> Report {
        guard !isBusy else { throw WorkdayError.scheduling("正在更新闹钟，请稍候再试。") }
        isBusy = true
        defer { isBusy = false }
        report = nil
        var rules = rules ?? state.rules
        let plan = try WorkdayPlanner.plan(rules: rules, datasets: datasets, now: now)
        var issues = [String](), actual = [WorkdaySystemAlarm]()
        var initialRead = Result { try system.alarms() }
        var authorization = system.authorization
        if requestPermission && authorization == .notDetermined &&
            plan.occurrences.contains(where: { !state.completed.contains($0.id) }) {
            let completedBeforeRequest = state.completed
            do {
                authorization = try await system.requestAuthorization()
                if authorization == .authorized { initialRead = Result { try system.alarms() } }
            } catch { issues.append(error.localizedDescription) }
            // The stop intent can save a completion while the permission prompt is open.
            let newlyCompleted = state.completed.subtracting(completedBeforeRequest)
            let stopped = state.owned.filter { newlyCompleted.contains($0.id) }
            for index in rules.indices where stopped.contains(where: { matchesOneTime($0, rule: rules[index]) }) {
                rules[index].enabled = false
            }
        }
        let initialReadSucceeded: Bool
        switch initialRead {
        case .success(let alarms):
            actual = alarms
            initialReadSucceeded = true
        case .failure(let error):
            issues.append("无法读取系统闹钟：\(error.localizedDescription)")
            initialReadSucceeded = false
        }

        let enabledRules = Dictionary(uniqueKeysWithValues: rules.filter(\.enabled).map { ($0.id, $0) })
        let eligible = plan.occurrences.filter { enabledRules[$0.ruleID] != nil }
        let desired = eligible.filter { !state.completed.contains($0.id) }
        let eligibleIDs = Set(eligible.map(\.id))
        let desiredIDs = Set(desired.map(\.id))
        let oldOwned = Dictionary(uniqueKeysWithValues: state.owned.map { ($0.id, $0) })

        let actualIDs = Set(actual.map(\.id))
        let canSchedule = initialReadSucceeded && authorization == .authorized
        var pending = canSchedule ? desired.filter { !actualIDs.contains($0.id) }[...] : ArraySlice()
        var next = state
        next.rules = rules
        if canSchedule {
            next.owned.removeAll { !actualIDs.contains($0.id) &&
                !(state.completed.contains($0.id) && eligibleIDs.contains($0.id)) }
        }
        // Record each batch durably before attempting its writes. A full year
        // of candidates must not exhaust the journal before any system calls.
        var batch = reserveBatch(pending, in: &next)
        try WorkdayPersistence.write(next, to: file); state = next

        let retained = Set(actual.filter {
            guard !state.completed.contains($0.id), let occurrence = oldOwned[$0.id],
                  let rule = enabledRules[occurrence.ruleID] else { return false }
            // AlarmKit removes a one-shot alarm after it alerts and stops. A
            // still-present due alarm may be just about to start alerting.
            return $0.ringing || matchesDueOccurrence(occurrence, rule: rule, datasets: datasets, now: now)
        }.map(\.id))
        var cancelFailed = false
        var obsoleteCancellations = Set<UUID>()
        for alarm in actual where canSchedule && oldOwned[alarm.id] != nil && !desiredIDs.contains(alarm.id)
            && !retained.contains(alarm.id) {
            do {
                try system.cancel(alarm.id)
                if !eligibleIDs.contains(alarm.id) { obsoleteCancellations.insert(alarm.id) }
            }
            catch {
                cancelFailed = true
                issues.append("有旧闹钟未能取消，请重试：\(error.localizedDescription)")
                break
            }
        }

        if !desired.isEmpty && authorization != .authorized {
            issues.append(WorkdayError.permissionDenied.localizedDescription)
        }
        // Failed reads/cancellations must not be followed by blind duplicate writes.
        var capacityReached = false
        if canSchedule && !cancelFailed {
            scheduleBatches: while !pending.isEmpty && !Task.isCancelled {
                if batch.isEmpty {
                    var prepared = state
                    // A rule edit can cancel an entire full journal. Reclaim only
                    // confirmed removals, without dropping consumed future IDs.
                    if prepared.owned.count == Self.ownershipLimit && !obsoleteCancellations.isEmpty {
                        do {
                            let remaining = Set(try system.alarms().map(\.id))
                            prepared.owned.removeAll { obsoleteCancellations.contains($0.id) && !remaining.contains($0.id) }
                            obsoleteCancellations.removeAll()
                        } catch {
                            issues.append("无法核对旧闹钟是否已取消，请重试：\(error.localizedDescription)")
                            break
                        }
                    }
                    batch = reserveBatch(pending, in: &prepared)
                    guard !batch.isEmpty else {
                        issues.append("本机闹钟记录已满。系统已排的闹钟会保留，有空位时会继续补排。")
                        break
                    }
                    do { try WorkdayPersistence.write(prepared, to: file); state = prepared }
                    catch {
                        issues.append("暂时无法保存补排进度：\(error.localizedDescription)")
                        break
                    }
                }
                for item in batch where !state.completed.contains(item.id) {
                    guard !Task.isCancelled else { break scheduleBatches }
                    do { try await system.schedule(item) }
                    catch WorkdayAlarmSystemError.capacityReached {
                        capacityReached = true
                        break scheduleBatches
                    } catch {
                        issues.append("部分闹钟尚未排程，请重试：\(error.localizedDescription)")
                        break scheduleBatches
                    }
                }
                pending = pending.dropFirst(batch.count)
                batch = []
            }
        }
        var confirmedIDs = Set<UUID>()
        var finalReadSucceeded = false
        do {
            actual = try system.alarms()
            confirmedIDs = Set(actual.map(\.id))
            finalReadSucceeded = true
        } catch { issues.append("系统状态回读失败，请重新检查：\(error.localizedDescription)") }

        authorization = system.authorization
        let journal = Dictionary(uniqueKeysWithValues: state.owned.map { ($0.id, $0) })
        if finalReadSucceeded && authorization == .authorized {
            // The readback distinguishes an uncertain write from a confirmed
            // absence. Keep a consumed future ID until it leaves the plan.
            var clean = state
            for index in clean.rules.indices {
                let rule = clean.rules[index]
                guard rule.enabled, let fire = rule.oneTimeFireDate else { continue }
                if fire <= now && !actual.contains(where: {
                    matchesOneTime(journal[$0.id], rule: rule)
                }) {
                    clean.rules[index].enabled = false
                }
            }
            clean.owned = clean.owned.filter { confirmedIDs.contains($0.id) ||
                (clean.completed.contains($0.id) && eligibleIDs.contains($0.id)) }
            clean.completed = clean.completed.intersection(Set(clean.owned.map(\.id)))
            do { try WorkdayPersistence.write(clean, to: file); state = clean }
            catch { issues.append("排程已执行，但状态保存失败：\(error.localizedDescription)") }
        }
        let outstanding = desired.filter { !state.completed.contains($0.id) }
        let confirmed = authorization == .authorized ? outstanding.filter { confirmedIDs.contains($0.id) } : []
        let earlierUnconfirmed = confirmed.last.map { last in
            outstanding.filter { $0.date < last.date && !confirmedIDs.contains($0.id) }.count
        } ?? 0
        let obsolete = confirmedIDs.intersection(oldOwned.keys).subtracting(desiredIDs).subtracting(retained).count
        let value = Report(confirmed: confirmed, missingYears: plan.missingYears, issues: issues,
                           unconfirmedCount: outstanding.count - confirmed.count, earlierUnconfirmedCount: earlierUnconfirmed,
                           capacityReached: capacityReached, obsoleteCount: obsolete, checkedAt: now)
        report = value
        return value
    }
}
