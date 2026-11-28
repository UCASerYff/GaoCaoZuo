import Foundation
import Darwin

enum ScreenshotGaoRequestPhase: String, Codable {
    case received, approved, executing, completed, partial, cancelled, failed, unsupported
    var isTerminal: Bool { [.completed,.partial,.cancelled,.failed,.unsupported].contains(self) }
}

struct ScreenshotGaoProcessedRequest: Codable, Equatable, Identifiable {
    var requestID: String
    var manifestSHA256: String
    var action: String
    var sourceBundleID: String
    var kind: String
    var receivedAt: String
    var updatedAt: String
    var phase: ScreenshotGaoRequestPhase
    var resultPackageName: String?
    var errorCode: String?
    var ocrReturnBinding: ScreenshotOCRReturnBinding? = nil
    var resultManifestSHA256: String? = nil
    var automaticReturn: ScreenshotOCRReturnStatus? = nil
    var ocrStage: ScreenshotGaoOCRStage? = nil
    var id: String { requestID }
}

enum ScreenshotGaoRequestReceipt {
    case new(ScreenshotGaoProcessedRequest)
    case duplicate(ScreenshotGaoProcessedRequest)
    var record: ScreenshotGaoProcessedRequest { switch self { case .new(let r), .duplicate(let r): return r } }
}

/// Records are append/update metadata only. Invalid or newer files disable processing instead of erasing history.
final class ScreenshotGaoProcessedRequestStore: @unchecked Sendable {
    private struct Envelope: Codable { var schemaVersion: Int; var records: [ScreenshotGaoProcessedRequest] }
    private let directory: ScreenshotGaoFixedFD
    private let lock = NSLock()
    private var records: [String:ScreenshotGaoProcessedRequest]
    private var persistedDigest: String?
    init(root: URL) throws {
        directory = try ScreenshotGaoPrivateIO.directory(root,create:true,requirePrivate:true)
        let fd = openat(directory.value,"ProcessedRequests.json",O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw ScreenshotGaoActionContract.reject("recordUnreadable","交接历史无法读取，已停止接收，未覆盖旧记录。") }
            records = [:]; persistedDigest = nil; return
        }
        do {
            let bytes = try ScreenshotGaoPrivateIO.read(ScreenshotGaoFixedFD(fd),maximum:16_777_216)
            let envelope = try JSONDecoder().decode(Envelope.self,from:bytes)
            guard envelope.schemaVersion == 1, envelope.records.count <= 100_000 else { throw ScreenshotGaoActionContract.reject("recordUnsupported","交接历史版本或记录数量暂不支持，未覆盖旧记录。") }
            var indexed: [String:ScreenshotGaoProcessedRequest] = [:]
            for record in envelope.records {
                guard UUID(uuidString:record.requestID) != nil, ScreenshotGaoActionContract.validSHA(record.manifestSHA256), ScreenshotGaoActionContract.knownActions.contains(record.action), ScreenshotGaoActionContract.validBundleID(record.sourceBundleID), ["request","result"].contains(record.kind), ScreenshotGaoActionContract.date(record.receivedAt) != nil, ScreenshotGaoActionContract.date(record.updatedAt) != nil, indexed[UUID(uuidString:record.requestID)!.uuidString] == nil else { throw ScreenshotGaoActionContract.reject("recordCorrupt","交接历史损坏，已停止接收，未覆盖旧记录。") }
                if let package = record.resultPackageName { guard Self.safeResultName(package) else { throw ScreenshotGaoActionContract.reject("recordCorrupt","交接结果记录损坏，未覆盖旧记录。") } }
                guard Self.isValidOCRRecord(record) else { throw ScreenshotGaoActionContract.reject("recordCorrupt","OCR 回传记录损坏，未覆盖旧记录。") }
                indexed[UUID(uuidString:record.requestID)!.uuidString] = record
            }
            records = indexed; persistedDigest = ScreenshotFileSafety.digest(bytes)
        } catch let error as ScreenshotGaoActionIssue { throw error }
        catch { throw ScreenshotGaoActionContract.reject("recordCorrupt","交接历史损坏，已停止接收，未覆盖旧记录。") }
    }
    func lookup(_ requestID: String) -> ScreenshotGaoProcessedRequest? {
        lock.lock(); defer { lock.unlock() }; return records[UUID(uuidString:requestID)?.uuidString ?? requestID]
    }
    func allRecords() -> [ScreenshotGaoProcessedRequest] {
        lock.lock(); defer { lock.unlock() }; return records.values.sorted { $0.receivedAt > $1.receivedAt }
    }
    @discardableResult func receive(_ package: ScreenshotGaoValidatedPackage, now: Date = Date()) throws -> ScreenshotGaoRequestReceipt {
        lock.lock(); defer { lock.unlock() }
        let m = package.manifest
        let canonicalID = UUID(uuidString:m.requestID)!.uuidString
        if let existing = records[canonicalID] {
            guard existing.manifestSHA256 == package.manifestSHA256 else { throw ScreenshotGaoActionContract.reject("requestCollision","同一请求编号的内容已改变，已拒绝重复执行。") }
            return .duplicate(existing)
        }
        guard records.count < 100_000 else { throw ScreenshotGaoActionContract.reject("recordLimit","交接历史已达上限，请保留记录后处理。") }
        let record = ScreenshotGaoProcessedRequest(requestID:m.requestID,manifestSHA256:package.manifestSHA256,action:m.action,sourceBundleID:m.sourceBundleID,kind:m.kind,receivedAt:ScreenshotGaoActionContract.timestamp(now),updatedAt:ScreenshotGaoActionContract.timestamp(now),phase:.received,ocrReturnBinding:ScreenshotOCRReturnBinding(package),ocrStage:package.ocrStageLease?.stage)
        var next = records; next[canonicalID] = record
        try persist(next); records = next
        return .new(record)
    }
    @discardableResult func transition(requestID: String, to phase: ScreenshotGaoRequestPhase, resultPackageName: String? = nil, errorCode: String? = nil, now: Date = Date(), resultManifestSHA256: String? = nil) throws -> ScreenshotGaoProcessedRequest {
        lock.lock(); defer { lock.unlock() }
        let canonicalID = UUID(uuidString:requestID)?.uuidString ?? requestID
        guard var record = records[canonicalID] else { throw ScreenshotGaoActionContract.reject("unknownRequest","交接请求不存在，未执行动作。") }
        if record.phase == phase { return record }
        guard !record.phase.isTerminal else { throw ScreenshotGaoActionContract.reject("alreadyProcessed","该请求已处理，不能重复执行。") }
        let allowed: Bool
        switch record.phase {
        case .received: allowed = [.approved,.cancelled,.failed,.unsupported].contains(phase)
        case .approved: allowed = [.executing,.cancelled,.failed,.unsupported].contains(phase)
        case .executing: allowed = [.completed,.partial,.cancelled,.failed,.unsupported].contains(phase)
        default: allowed = false
        }
        guard allowed, resultPackageName == nil || Self.safeResultName(resultPackageName!), errorCode == nil || errorCode!.utf8.count <= 256 else { throw ScreenshotGaoActionContract.reject("invalidTransition","交接状态转换无效，未重复执行。") }
        record.phase = phase; record.updatedAt = ScreenshotGaoActionContract.timestamp(now)
        record.resultPackageName = resultPackageName ?? record.resultPackageName; record.errorCode = errorCode
        record.resultManifestSHA256 = resultManifestSHA256
        guard Self.isValidOCRRecord(record) else { throw ScreenshotGaoActionContract.reject("invalidTransition","OCR 回传状态转换无效。") }
        var next = records; next[canonicalID] = record
        try persist(next); records = next
        return record
    }
    func recordAutomaticOCRReturn(requestID: String, packageName: String, digest: String, status: ScreenshotOCRReturnStatus) throws {
        lock.lock(); defer { lock.unlock() }
        guard let identifier = UUID(uuidString: requestID)?.uuidString, var record = records[identifier],
              record.requestID == requestID, record.phase == .completed, record.ocrReturnBinding != nil,
              record.resultPackageName == packageName, record.resultManifestSHA256 == digest else {
            throw ScreenshotGaoActionContract.reject("resultChanged", "已保存交接结果与历史记录不一致。")
        }
        if record.automaticReturn == .published || record.automaticReturn == status { return }
        record.automaticReturn = status
        var next = records; next[identifier] = record
        try persist(next); records = next
    }

    /// Only the exact stage pinned to new durable intake is eligible. The request id,
    /// manifest digest, result package, and return status remain in the ledger.
    func reclaimOCRStages(now: Date = Date(), beforeCommit: (() throws -> Void)? = nil) -> Date? {
        lock.lock()
        let stages = records.filter { $0.value.ocrStage != nil }
        let expected = persistedDigest
        lock.unlock()
        guard !stages.isEmpty, let expected,
              (try? currentDigest()) == expected else { return nil }

        var nextExpiry: Date?
        for (identifier, record) in stages {
            guard !Task.isCancelled, let stage = record.ocrStage, let expiry = stage.expiry else { continue }
            switch record.phase {
            case .executing, .partial, .failed, .unsupported:
                // Interrupted or unsuccessful work can still need its input for recovery.
                continue
            case .received, .approved:
                if now < expiry {
                    nextExpiry = min(nextExpiry ?? expiry, expiry)
                    continue
                }
            case .completed, .cancelled:
                break
            }
            _ = try? ScreenshotGaoOCRStageCleanup.reclaim(record: record, in: directory, now: now) { remove in
                try beforeCommit?()
                return try authorizeOCRStageRemoval(identifier, expected: record, now: now, remove: remove)
            }
        }
        return nextExpiry
    }

    private func authorizeOCRStageRemoval(_ identifier: String, expected: ScreenshotGaoProcessedRequest, now: Date,
                                         remove: () throws -> Bool) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var current = records[identifier], current == expected else { return false }
        let writer = try lockWriter()
        defer { _ = flock(writer.value, LOCK_UN) }
        guard try currentDigest() == persistedDigest else { return false }
        if [.received, .approved].contains(current.phase) {
            guard let expiry = current.ocrStage?.expiry, now >= expiry else { return false }
            current.phase = .cancelled
            current.errorCode = "expired"
            current.updatedAt = ScreenshotGaoActionContract.timestamp(now)
            var next = records; next[identifier] = current
            // While the stage lease is held, publish terminal history before any unlink.
            try persistWithWriter(next); records = next
        }
        guard try remove() else { return false }
        var next = records
        next[identifier]?.ocrStage = nil
        // The stage identity makes the last metadata update safe to retry after a crash.
        try persistWithWriter(next); records = next
        return true
    }

    private static func isValidOCRRecord(_ record: ScreenshotGaoProcessedRequest) -> Bool {
        if let stage = record.ocrStage {
            guard stage.expiry != nil, record.kind == "request", record.action == ScreenshotOCRReturnBinding.action,
                  record.ocrReturnBinding == nil || (record.ocrReturnBinding?.createdAt == stage.createdAt &&
                    record.ocrReturnBinding?.expiresAt == stage.expiresAt) else { return false }
        }
        if let binding = record.ocrReturnBinding {
            guard binding.isValid, binding.requestID == record.requestID, binding.requestManifestSHA256 == record.manifestSHA256,
                  binding.sourceBundleID == record.sourceBundleID, record.action == ScreenshotOCRReturnBinding.action,
                  record.kind == "request" else { return false }
        }
        if let digest = record.resultManifestSHA256 {
            guard ScreenshotGaoActionContract.validSHA(digest), record.phase == .completed,
                  record.resultPackageName != nil, record.ocrReturnBinding != nil else { return false }
        }
        return record.automaticReturn == nil || record.resultManifestSHA256 != nil
    }
    private func currentDigest() throws -> String? {
        let currentFD = openat(directory.value,"ProcessedRequests.json",O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if currentFD >= 0 {
            let current = try ScreenshotGaoPrivateIO.read(ScreenshotGaoFixedFD(currentFD),maximum:16_777_216)
            return ScreenshotFileSafety.digest(current)
        }
        guard errno == ENOENT else { throw ScreenshotGaoActionContract.reject("recordConflict","交接历史已变化或无法读取，未覆盖旧记录。") }
        return nil
    }

    private func lockWriter() throws -> ScreenshotGaoFixedFD {
        let writer = try ScreenshotGaoFixedFD(openat(directory.value, ".ProcessedRequests.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600)))
        let status = try writer.statValue()
        try ScreenshotGaoPrivateIO.checkRegular(status)
        guard status.st_mode & 0o077 == 0, flock(writer.value, LOCK_EX | LOCK_NB) == 0 else {
            throw ScreenshotGaoActionContract.reject("recordConflict", "交接历史正在由其他窗口或程序修改，未覆盖旧记录。")
        }
        return writer
    }

    private func persist(_ indexed: [String:ScreenshotGaoProcessedRequest]) throws {
        let writer = try lockWriter()
        defer { _ = flock(writer.value, LOCK_UN) }
        try persistWithWriter(indexed)
    }

    private func persistWithWriter(_ indexed: [String:ScreenshotGaoProcessedRequest]) throws {
        guard try currentDigest() == persistedDigest else { throw ScreenshotGaoActionContract.reject("recordConflict","交接历史已被其他窗口或程序修改，请重新打开后处理。") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        let data = try encoder.encode(Envelope(schemaVersion:1,records:indexed.values.sorted {$0.requestID < $1.requestID}))
        guard data.count <= 16_777_216 else { throw ScreenshotGaoActionContract.reject("recordLimit","交接历史超过安全大小，已停止修改。") }
        try ScreenshotGaoPrivateIO.atomicJSON(data,directory:directory,name:"ProcessedRequests.json")
        persistedDigest = ScreenshotFileSafety.digest(data)
    }
    private static func safeResultName(_ value: String) -> Bool { value.hasSuffix(".gaoaction") && !value.contains("/") && !value.contains("\\") && !value.contains("\0") && value.utf8.count <= 128 }
}
