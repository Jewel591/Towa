import CoreData
import Foundation
import Observation
import Security

/// 一条配对记录。配对身份只存在钥匙串里，配对时间取钥匙串条目的创建时间。
nonisolated struct MacPairing: Identifiable, Equatable, Sendable {
    let host: String
    let pairedAt: Date?
    var historyID: String? = nil
    var id: String { host }
}

/// 一次桌面会话。`live` 表示会话仍在进行，此时 `endedAt` 是最后一次确认仍在连接的时间。
nonisolated struct MacSession: Identifiable, Equatable, Sendable {
    let id: UUID
    let host: String
    let startedAt: Date
    var endedAt: Date
    var live: Bool
    var historyID: String? = nil

    // 旧库只保存显示名。保留旧行，新的 host 列携带版本、公开身份和连接时的名称。
    // 固定前缀与公钥合计超过 Bonjour 设备名的最大字节数。
    private static let prefix = "towa:authenticated-session:v1:"
    static func storedHost(_ name: String, identity: String?) -> String {
        guard let identity else { return name }
        return prefix + identity + ":" + name
    }

    static func owner(of stored: String) -> (name: String, identity: String?) {
        guard stored.hasPrefix(prefix),
              let separator = stored.dropFirst(prefix.count).firstIndex(of: ":") else { return (stored, nil) }
        let id = String(stored[stored.index(stored.startIndex, offsetBy: prefix.count)..<separator])
        guard Data(base64Encoded: id)?.count == 32 else { return (stored, nil) }
        return (String(stored[stored.index(after: separator)...]), id)
    }

    var duration: Duration { .seconds(max(0, Int(endedAt.timeIntervalSince(startedAt).rounded()))) }
}

nonisolated enum MacActivity {
    struct Year: Identifiable, Equatable {
        let year: Int
        let sessions: [MacSession]
        var id: Int { year }
    }

    /// 年份新的在前，同一年内开始时间晚的在前。
    static func years(_ sessions: [MacSession], calendar: Calendar) -> [Year] {
        let sorted = sessions.sorted { $0.startedAt > $1.startedAt }
        var result: [Year] = []
        for session in sorted {
            let year = calendar.component(.year, from: session.startedAt)
            if let last = result.last, last.year == year {
                result[result.count - 1] = Year(year: year, sessions: last.sessions + [session])
            } else {
                result.append(Year(year: year, sessions: [session]))
            }
        }
        return result
    }

    /// 每台 Mac 最近开始的一次会话，用于配对列表的状态行。
    static func latest(_ sessions: [MacSession], by key: (MacSession) -> String?) -> [String: MacSession] {
        sessions.reduce(into: [:]) { result, session in
            guard let id = key(session) else { return }
            if let known = result[id], known.startedAt >= session.startedAt { return }
            result[id] = session
        }
    }

    /// 已配对的 Mac 按最近会话排序，没有会话的按名称排在后面。
    static func ordered(_ pairings: [MacPairing], latest: [String: MacSession]) -> [MacPairing] {
        pairings.sorted { a, b in
            switch (latest[a.host]?.startedAt, latest[b.host]?.startedAt) {
            case let (x?, y?): x > y
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.host.localizedStandardCompare(b.host) == .orderedAscending
            }
        }
    }
}

@MainActor
protocol MacRecordStorage {
    func pairings() throws -> [MacPairing]
    /// 删除一台 Mac 的配对身份。会话记录不随之删除。
    func forget(host: String) throws
    func sessions() throws -> [MacSession]
    /// 记录一次会话开始，返回后续更新用的标识。
    func begin(host: String, at date: Date) throws -> UUID
    /// 会话仍在进行，只推进最后确认时间。
    func touch(_ id: UUID, at date: Date) throws
    func finish(_ id: UUID, at date: Date) throws
}

extension HostIdentity {
    static func recordPairings() throws -> [MacPairing] {
        try accounts().map { original in
            var pairing = original
            // 早期独立版本没有写入公开身份属性。仅为这种条目读取已有凭据。
            if pairing.historyID == nil {
                pairing.historyID = try Self(account: pairing.host).binding()?.peer.base64EncodedString()
            }
            return pairing
        }
    }
    /// 钥匙串里全部已配对的 Mac。
    nonisolated static func accounts() throws -> [MacPairing] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.towa.community.Host.v1",
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = items as? [[String: Any]] else { throw LinkError.pairingRead }
        return try rows.map { row in
            guard let host = row[kSecAttrAccount as String] as? String else { throw LinkError.pairingRead }
            return MacPairing(host: host, pairedAt: row[kSecAttrCreationDate as String] as? Date,
                              historyID: row[kSecAttrComment as String] as? String)
        }
    }
}

/// 会话记录单独存一个库，不与草稿库共用文件：草稿是唯一副本，记录库的任何变更都不触及它。
@MainActor
final class LocalMacRecords: MacRecordStorage {
    private let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    private let location: URL?
    private let paired: () throws -> [MacPairing]
    private let unpair: (String) throws -> Void
    private var coordinator: NSPersistentStoreCoordinator?

    init(location: URL?, paired: @escaping () throws -> [MacPairing], unpair: @escaping (String) throws -> Void) {
        self.location = location
        self.paired = paired
        self.unpair = unpair
    }

    func pairings() throws -> [MacPairing] { try paired() }

    func forget(host: String) throws { try unpair(host) }

    private func open() throws {
        guard coordinator == nil else { return }
        let model = NSManagedObjectModel()
        let entity = NSEntityDescription()
        entity.name = "DesktopSessionLog"
        entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        let fields: [(String, NSAttributeType)] = [
            ("id", .UUIDAttributeType), ("host", .stringAttributeType),
            ("startedAt", .dateAttributeType), ("endedAt", .dateAttributeType), ("live", .booleanAttributeType),
        ]
        entity.properties = fields.map { name, type in
            let attribute = NSAttributeDescription()
            attribute.name = name
            attribute.attributeType = type
            attribute.isOptional = false
            return attribute
        }
        entity.uniquenessConstraints = [["id"]]
        model.entities = [entity]
        let stack = NSPersistentStoreCoordinator(managedObjectModel: model)
        if let location {
            var folder = location.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            try stack.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: location,
                                         options: [NSPersistentStoreFileProtectionKey: FileProtectionType.completeUnlessOpen])
        } else {
            try stack.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        }
        context.persistentStoreCoordinator = stack
        coordinator = stack
        // 上次进程没来得及收尾的会话不再算进行中，时长停在最后一次确认的时间。
        let request = NSFetchRequest<NSManagedObject>(entityName: "DesktopSessionLog")
        request.predicate = NSPredicate(format: "live == YES")
        for row in try context.fetch(request) { row.setValue(false, forKey: "live") }
        try save()
    }

    private func save() throws {
        guard context.hasChanges else { return }
        do { try context.save() } catch { context.rollback(); throw error }
    }

    private func row(_ id: UUID) throws -> NSManagedObject? {
        try open()
        let request = NSFetchRequest<NSManagedObject>(entityName: "DesktopSessionLog")
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    func sessions() throws -> [MacSession] {
        try open()
        let request = NSFetchRequest<NSManagedObject>(entityName: "DesktopSessionLog")
        request.sortDescriptors = [NSSortDescriptor(key: "startedAt", ascending: false)]
        return try context.fetch(request).compactMap { row in
            guard let id = row.value(forKey: "id") as? UUID, let host = row.value(forKey: "host") as? String,
                  let startedAt = row.value(forKey: "startedAt") as? Date,
                  let endedAt = row.value(forKey: "endedAt") as? Date else { return nil }
            let owner = MacSession.owner(of: host)
            return MacSession(id: id, host: owner.name, startedAt: startedAt, endedAt: endedAt,
                              live: row.value(forKey: "live") as? Bool ?? false, historyID: owner.identity)
        }
    }

    func begin(host: String, at date: Date) throws -> UUID {
        try open()
        let id = UUID()
        let row = NSEntityDescription.insertNewObject(forEntityName: "DesktopSessionLog", into: context)
        row.setValue(id, forKey: "id")
        row.setValue(host, forKey: "host")
        row.setValue(date, forKey: "startedAt")
        row.setValue(date, forKey: "endedAt")
        row.setValue(true, forKey: "live")
        try save()
        return id
    }

    func touch(_ id: UUID, at date: Date) throws {
        guard let row = try row(id) else { return }
        row.setValue(date, forKey: "endedAt")
        try save()
    }

    func finish(_ id: UUID, at date: Date) throws {
        guard let row = try row(id) else { return }
        row.setValue(date, forKey: "endedAt")
        row.setValue(false, forKey: "live")
        try save()
    }
}

/// 配对与会话记录的界面状态。设备列表、记录页与桌面会话共用同一个实例，多窗口下互相可见。
@MainActor @Observable
final class MacRecordsModel {
    private let storage: any MacRecordStorage
    private let readViewerID: @Sendable (String) async throws -> String?
    private let now: () -> Date
    let direct: DirectBook
    private var checkpoints: [UUID: Date] = [:]
    private(set) var pairingsUnavailable = false
    private(set) var pairings: [MacPairing] = []
    private(set) var sessions: [MacSession] = []

    init(storage: any MacRecordStorage, direct: DirectBook = DirectBook(),
         readViewerID: @escaping @Sendable (String) async throws -> String? = { _ in nil },
         now: @escaping () -> Date = Date.init) {
        self.readViewerID = readViewerID
        self.direct = direct
        self.storage = storage
        self.now = now
    }

    func viewerID(for pairing: MacPairing) async -> String? {
        guard !pairingsUnavailable, pairings.contains(pairing) else { return nil }
        do {
            let value = try await readViewerID(pairing.host)
            guard !Task.isCancelled, !pairingsUnavailable, pairings.contains(pairing) else { return nil }
            return value
        } catch {
            trace("viewer ID read failed")
            return nil
        }
    }

    func sessions(for pairing: MacPairing?) -> [MacSession] {
        guard let id = pairing?.historyID else { return [] }
        return sessions.filter { $0.historyID == id }
    }

    private func latest(for pairings: [MacPairing]) -> [String: MacSession] {
        let byID = MacActivity.latest(sessions, by: \.historyID)
        return pairings.reduce(into: [:]) { result, pairing in
            if let id = pairing.historyID { result[pairing.host] = byID[id] }
        }
    }
    var latest: [String: MacSession] { latest(for: pairings) }

    func years(host: String, calendar: Calendar = .current) -> [MacActivity.Year] {
        MacActivity.years(sessions(for: pairings.first { $0.host == host }), calendar: calendar)
    }

    func reload() {
        do {
            sessions = try storage.sessions()
        } catch {
            trace("activity read failed")
        }
        do {
            let current = try storage.pairings()
            pairings = MacActivity.ordered(current, latest: latest(for: current))
            pairingsUnavailable = false
        } catch {
            pairingsUnavailable = true
            trace("pairing list read failed")
        }
    }

    /// 用户主动忘记一台 Mac：只删除配对身份，会话记录保留，重新配对后仍能看到。
    @discardableResult func forget(host: String) -> Bool {
        do {
            try storage.forget(host: host)
            direct.forget(account: host)
            reload()
            return true
        } catch {
            trace("forget failed")
            return false
        }
    }

    /// 首帧到达时开始一条记录。写入失败只影响记录，不影响会话本身。
    func begin(host: String, historyID: String? = nil) -> UUID? {
        do {
            let start = now()
            let id = try storage.begin(host: MacSession.storedHost(host, identity: historyID), at: start)
            checkpoints[id] = start
            reload()
            return id
        } catch {
            trace("activity write failed")
            return nil
        }
    }

    /// 每条会话独立推进最后确认时间，进程结束后可恢复已记录的时长。
    func touch(_ id: UUID?) {
        guard let id, let checkpoint = checkpoints[id] else { return }
        let date = now()
        guard date.timeIntervalSince(checkpoint) >= 60 else { return }
        checkpoints[id] = date
        do { try storage.touch(id, at: date) } catch { trace("activity write failed") }
    }

    func finish(_ id: UUID?) {
        guard let id else { return }
        checkpoints.removeValue(forKey: id)
        do {
            try storage.finish(id, at: now())
            reload()
        } catch {
            trace("activity write failed")
        }
    }

    private func trace(_ message: String) {
        #if DEBUG
        LinkTrace.shared.record(message)
        #endif
    }
}
