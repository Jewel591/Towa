import CoreData
import CryptoKit
import Foundation

// 只保存未完成的编辑与需要核对的发送，不保存已结束的聊天历史。
nonisolated struct DraftRecord: Codable, Equatable {
    let text: String
    let uncertain: String?
}

nonisolated struct LocalDraftEntry: Identifiable, Equatable {
    let id: String
    let record: DraftRecord
}

@MainActor
protocol DesktopDraftStorage {
    var windows: DraftWindows { get }
    func localEntries() throws -> [LocalDraftEntry]
    func read(host: String) throws -> DraftRecord?
    func save(_ record: DraftRecord, host: String) throws
}

@MainActor
final class LocalDesktopDrafts: DesktopDraftStorage {
    let windows = DraftWindows()
    private let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    private let location: URL?
    private var coordinator: NSPersistentStoreCoordinator?

    init(location: URL?) { self.location = location }

    private func open() throws {
        guard coordinator == nil else { return }
        let model = NSManagedObjectModel()
        let entity = NSEntityDescription()
        entity.name = "HostDraft"
        entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        let key = NSAttributeDescription()
        key.name = "hostKey"
        key.attributeType = .stringAttributeType
        let payload = NSAttributeDescription()
        payload.name = "payload"
        payload.attributeType = .binaryDataAttributeType
        entity.properties = [key, payload]
        entity.uniquenessConstraints = [["hostKey"]]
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
    }

    private func row(key: String) throws -> NSManagedObject? {
        try open()
        let request = NSFetchRequest<NSManagedObject>(entityName: "HostDraft")
        request.predicate = NSPredicate(format: "hostKey == %@", key)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private func key(_ host: String) -> String {
        Data(SHA256.hash(data: Data(host.utf8))).base64EncodedString()
    }

    /// 仅在本机主动打开草稿列表时读取，不需要配对，不把内容发给任何主机。
    func localEntries() throws -> [LocalDraftEntry] {
        try open()
        let request = NSFetchRequest<NSManagedObject>(entityName: "HostDraft")
        request.sortDescriptors = [NSSortDescriptor(key: "hostKey", ascending: true)]
        return try context.fetch(request).compactMap { row in
            guard let id = row.value(forKey: "hostKey") as? String,
                  let payload = row.value(forKey: "payload") as? Data else { throw CocoaError(.fileReadCorruptFile) }
            let entry = try JSONDecoder().decode(DraftRecord.self, from: payload)
            return entry.text.isEmpty && entry.uncertain == nil ? nil : LocalDraftEntry(id: id, record: entry)
        }
    }

    func read(host: String) throws -> DraftRecord? {
        guard let object = try row(key: key(host)) else { return nil }
        guard let bytes = object.value(forKey: "payload") as? Data else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(DraftRecord.self, from: bytes)
    }

    func save(_ record: DraftRecord, host: String) throws {
        let id = key(host)
        let data = try JSONEncoder().encode(record)
        let found = try row(key: id)
        if found == nil && record.text.isEmpty && record.uncertain == nil { return }
        let object = found ?? NSEntityDescription.insertNewObject(forEntityName: "HostDraft", into: context)
        object.setValue(id, forKey: "hostKey")
        object.setValue(data, forKey: "payload")
        do { try context.save() } catch { context.rollback(); throw error }
    }
}

nonisolated struct DesktopPresentation: Equatable {
    let streaming: Bool
    let foreground: Bool
    let keepAwake: Bool
    var holdsDisplay: Bool { streaming && foreground && keepAwake }

    static func retainsDesktop(hasPicture: Bool, canRetry: Bool) -> Bool {
        hasPicture && canRetry
    }
}

// 同一主机只交给一个编辑窗口。窗口退出后，下一窗口接管当前进程的最新草稿。
@MainActor final class DraftWindows {
    fileprivate let owners = NSMapTable<NSString, DraftWindow>.strongToWeakObjects()
    fileprivate var drafts = DraftShelf()
    fileprivate var unreadable = Set<String>()
}

@MainActor final class DraftWindow {
    enum AccessError: Error { case busy }

    func owns(_ host: String, storage: any DesktopDraftStorage) -> Bool {
        storage.windows.owners.object(forKey: host as NSString) === self
    }

    /// 开始连接 `host` 前是否要先取得它的草稿。换了一台要取；同一台但上次没拿到写入权
    /// （别的窗口占用）也要重新取，否则会话在没有写入权的情况下建立，新输入的内容存不下来（#12）。
    func mustOpen(_ host: String, current: String?, storage: any DesktopDraftStorage) -> Bool {
        current != host || !owns(host, storage: storage)
    }

    func open(_ host: String, legacy: String? = nil, storage: any DesktopDraftStorage) throws -> PromptDraft {
        let windows = storage.windows
        // 一个窗口同一时间只编辑一台 Mac。换到另一台时交还此前那台的写入权；
        // 否则它一直被本窗口占着，回来时打不开旧稿，而 canSave 仍为真，空稿会被写回（#12）。
        let held = (windows.owners.keyEnumerator().allObjects as? [NSString] ?? [])
            .filter { $0 as String != host && windows.owners.object(forKey: $0) === self }
        held.forEach { windows.owners.removeObject(forKey: $0) }
        guard windows.owners.object(forKey: host as NSString) == nil else { throw AccessError.busy }
        windows.owners.setObject(self, forKey: host as NSString)
        if windows.drafts.contains(host) { return windows.drafts.take(for: host) }
        do {
            if let current = try storage.read(host: host) { return PromptDraft(record: current) }
            // 仅由已认证旧凭据提供回退索引。保留旧记录，后续写入只使用公钥索引。
            if let legacy, let record = try storage.read(host: legacy) {
                return PromptDraft(record: record)
            }
            return PromptDraft()
        } catch {
            windows.unreadable.insert(host)
            throw error
        }
    }

    func canSave(_ host: String, storage: any DesktopDraftStorage) -> Bool {
        owns(host, storage: storage) && !storage.windows.unreadable.contains(host)
    }

    func close(_ prompt: PromptDraft, host: String, storage: any DesktopDraftStorage) {
        guard owns(host, storage: storage) else { return }
        storage.windows.drafts.store(prompt, for: host)
        storage.windows.owners.removeObject(forKey: host as NSString)
    }
}
