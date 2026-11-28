import Darwin
import Foundation

/// Optional ownership for new OCR intake only. Older Exchange history has no such proof.
struct ScreenshotGaoOCRStage: Codable, Equatable {
    let name: String
    let createdAt: String
    let expiresAt: String
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int64
    let birthNanoseconds: Int64

    init(name: String, manifest: ScreenshotGaoActionManifest, directory: ScreenshotGaoFixedFD) throws {
        let identity = try directory.statValue()
        self.name = name
        createdAt = manifest.createdAt
        expiresAt = manifest.expiresAt
        device = identity.st_dev
        inode = identity.st_ino
        birthSeconds = Int64(identity.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(identity.st_birthtimespec.tv_nsec)
    }

    var expiry: Date? {
        guard UUID(uuidString: name)?.uuidString == name, inode != 0,
              (0..<1_000_000_000).contains(birthNanoseconds),
              let created = ScreenshotGaoActionContract.date(createdAt),
              let expires = ScreenshotGaoActionContract.date(expiresAt),
              expires > created, expires.timeIntervalSince(created) <= ScreenshotGaoActionContract.ttl else { return nil }
        return expires
    }

    func matches(_ status: stat) -> Bool {
        status.st_mode & S_IFMT == S_IFDIR && status.st_dev == device && status.st_ino == inode &&
        Int64(status.st_birthtimespec.tv_sec) == birthSeconds && Int64(status.st_birthtimespec.tv_nsec) == birthNanoseconds
    }
}

/// The intake survives across approval, detached OCR/PDF operations, and result publication.
final class ScreenshotGaoOCRStageLease: @unchecked Sendable {
    let stage: ScreenshotGaoOCRStage
    private let lock: ScreenshotGaoFixedFD

    init(directory: ScreenshotGaoFixedFD, name: String, manifest: ScreenshotGaoActionManifest) throws {
        stage = try ScreenshotGaoOCRStage(name: name, manifest: manifest, directory: directory)
        lock = try Self.lockManifest(in: directory)
    }

    func endUse() { _ = flock(lock.value, LOCK_UN) }

    static func lockManifest(in directory: ScreenshotGaoFixedFD) throws -> ScreenshotGaoFixedFD {
        let descriptor = try ScreenshotGaoFixedFD(openat(directory.value, "manifest.json", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        let status = try descriptor.statValue()
        try ScreenshotGaoPrivateIO.checkRegular(status)
        guard status.st_mode & 0o077 == 0, flock(descriptor.value, LOCK_EX | LOCK_NB) == 0 else {
            throw ScreenshotGaoActionContract.reject("stageInUse", "OCR 暂存仍在使用，已保留。")
        }
        return descriptor
    }
}

enum ScreenshotGaoOCRStageCleanup {
    static func reclaim(record: ScreenshotGaoProcessedRequest, in exchange: ScreenshotGaoFixedFD, now: Date,
                        authorize: (() throws -> Bool) throws -> Bool) throws -> Bool {
        guard let ownership = record.ocrStage, let expiry = ownership.expiry,
              record.kind == "request", record.action == ScreenshotOCRReturnBinding.action,
              UUID(uuidString: record.requestID) != nil,
              [.completed, .cancelled].contains(record.phase) ||
                ([.received, .approved].contains(record.phase) && now >= expiry) else { return false }
        return try reclaimInput(ownership, manifestSHA256: record.manifestSHA256, requestID: record.requestID,
                                sourceBundleID: record.sourceBundleID, in: exchange, authorize: authorize) {
            try prepareDerivedCleanup(record: record, in: exchange)
        }
    }

    /// A positively rejected duplicate/collision never acquired a journal reference to this fresh stage.
    static func discardUnregistered(_ package: ScreenshotGaoValidatedPackage, exchangeRoot: URL) throws {
        guard let lease = package.ocrStageLease else { return }
        lease.endUse()
        let exchange = try ScreenshotGaoPrivateIO.directory(exchangeRoot, requirePrivate: true)
        _ = try reclaimInput(lease.stage, manifestSHA256: package.manifestSHA256, requestID: package.manifest.requestID,
                             sourceBundleID: package.manifest.sourceBundleID, in: exchange, authorize: { try $0() }) {
            { true }
        }
    }

    private static func reclaimInput(_ ownership: ScreenshotGaoOCRStage, manifestSHA256: String, requestID: String,
                                     sourceBundleID: String, in exchange: ScreenshotGaoFixedFD,
                                     authorize: (() throws -> Bool) throws -> Bool,
                                     prepareDerivedCleanup: () throws -> (() throws -> Bool)?) throws -> Bool {
        guard let parent = try optionalDirectory(exchange, "Staging"),
              let stage = try optionalDirectory(parent, ownership.name) else { return try authorize { true } }
        guard try ownership.matches(stage.statValue()) else { return false }

        let names = try ScreenshotGaoSavedPackage.entries(in: stage, maximum: ScreenshotGaoActionContract.maximumItems + 1)
        // An interrupted cleanup may have unlinked the manifest after all input bytes were removed.
        if names.isEmpty { return try authorize { removeDirectory(stage, in: parent, name: ownership.name) } }
        let lease = try ScreenshotGaoOCRStageLease.lockManifest(in: stage)
        defer { _ = flock(lease.value, LOCK_UN) }
        let manifestStatus = try lease.statValue()
        let bytes = try ScreenshotGaoPrivateIO.read(lease, maximum: Int64(ScreenshotGaoActionContract.maximumManifestBytes))
        guard ScreenshotFileSafety.digest(bytes) == manifestSHA256 else { return false }
        let manifest = try ScreenshotGaoActionTransport.decodeManifest(bytes)
        guard manifest.kind == "request", manifest.action == ScreenshotOCRReturnBinding.action,
              manifest.targetBundleID == ScreenshotGaoActionContract.bundleID,
              manifest.requestID == requestID, manifest.sourceBundleID == sourceBundleID,
              manifest.createdAt == ownership.createdAt, manifest.expiresAt == ownership.expiresAt,
              let created = ScreenshotGaoActionContract.date(manifest.createdAt) else { return false }
        try ScreenshotGaoActionContract.validate(manifest, expectedTargetBundleID: ScreenshotGaoActionContract.bundleID, now: created)
        let files = Dictionary(uniqueKeysWithValues: manifest.items.enumerated().map { index, item in
            (ScreenshotGaoActionTransport.stagedName(for: item, at: index), item)
        })
        let verified = try verifiedFiles(in: stage, names: names.subtracting(["manifest.json"]), expected: files)
        guard let clearDerived = try prepareDerivedCleanup() else { return false }
        return try authorize {
            guard ScreenshotGaoSavedPackage.stillNamed(stage, in: parent, name: ownership.name),
                  try ScreenshotGaoSavedPackage.entries(in: stage, maximum: names.count) == names,
                  sameFile(named: "manifest.json", in: stage, as: manifestStatus),
                  try clearDerived(), unlinkVerified(verified, in: stage), fsync(stage.value) == 0,
                  sameFile(named: "manifest.json", in: stage, as: manifestStatus),
                  unlinkat(stage.value, "manifest.json", 0) == 0, fsync(stage.value) == 0 else { return false }
            return removeDirectory(stage, in: parent, name: ownership.name)
        }
    }

    private static func prepareDerivedCleanup(record: ScreenshotGaoProcessedRequest, in exchange: ScreenshotGaoFixedFD) throws -> (() throws -> Bool)? {
        let parent = try optionalDirectory(exchange, "Derived")
        let derived = try parent.flatMap { try optionalDirectory($0, record.requestID) }
        guard record.phase == .completed else {
            // Cancelled work may have a recovery draft or another retained output.
            if let derived { _ = try ScreenshotGaoSavedPackage.entries(in: derived, maximum: 0) }
            return {
                guard let currentParent = try optionalDirectory(exchange, "Derived"),
                      let current = try optionalDirectory(currentParent, record.requestID) else { return true }
                return try ScreenshotGaoSavedPackage.entries(in: current, maximum: 0).isEmpty
            }
        }

        guard let name = record.resultPackageName, name.hasSuffix(".gaoaction"),
              UUID(uuidString: String(name.dropLast(".gaoaction".count))) != nil,
              let outgoing = try optionalDirectory(exchange, "Outgoing"),
              let result = try optionalDirectory(outgoing, name) else { return nil }
        let saved = try ScreenshotGaoSavedPackage(directory: result)
        let manifest = saved.manifest
        guard manifest.kind == "result", manifest.status == "completed", manifest.action == record.action,
              manifest.inReplyTo == record.requestID, manifest.targetBundleID == record.sourceBundleID,
              manifest.provenance?["requestManifestSHA256"]?.stringValue == record.manifestSHA256,
              manifest.provenance?["localRecovery"] == nil,
              record.resultManifestSHA256 == nil || record.resultManifestSHA256 == ScreenshotFileSafety.digest(saved.bytes),
              let created = ScreenshotGaoActionContract.date(manifest.createdAt) else { return nil }
        try ScreenshotGaoActionContract.validate(manifest, expectedTargetBundleID: record.sourceBundleID, now: created)
        let payloadUnchanged = try saved.verifyPayloadForCleanup(in: result)
        guard ScreenshotGaoSavedPackage.stillNamed(result, in: outgoing, name: name), fsync(outgoing.value) == 0 else { return nil }
        let stillSaved = { ScreenshotGaoSavedPackage.stillNamed(result, in: outgoing, name: name) && payloadUnchanged() }
        guard let parent, let derived else {
            return {
                guard stillSaved() else { return false }
                guard let currentParent = try optionalDirectory(exchange, "Derived") else { return true }
                return try optionalDirectory(currentParent, record.requestID) == nil
            }
        }
        let names = try ScreenshotGaoSavedPackage.entries(in: derived, maximum: ScreenshotGaoActionContract.maximumItems)
        var files: [String: ScreenshotGaoActionItem] = [:]
        for item in manifest.items {
            let member = URL(fileURLWithPath: item.relativePath).lastPathComponent
            let original = String(member.dropFirst(9))
            guard String(member.prefix(9)).range(of: "^[0-9A-F]{8}-$", options: .regularExpression) != nil,
                  original.range(of: "^OCR-[1-9][0-9]{0,2}\\.(pdf|md|json|txt)$", options: .regularExpression) != nil,
                  files.updateValue(item, forKey: original) == nil else { return nil }
        }
        let verified = try verifiedFiles(in: derived, names: names, expected: files)
        return {
            guard stillSaved(), ScreenshotGaoSavedPackage.stillNamed(derived, in: parent, name: record.requestID),
                  try ScreenshotGaoSavedPackage.entries(in: derived, maximum: names.count) == names,
                  unlinkVerified(verified, in: derived), fsync(derived.value) == 0 else { return false }
            return removeDirectory(derived, in: parent, name: record.requestID)
        }
    }

    private static func optionalDirectory(_ parent: ScreenshotGaoFixedFD, _ name: String) throws -> ScreenshotGaoFixedFD? {
        var named = stat()
        if fstatat(parent.value, name, &named, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw ScreenshotGaoActionContract.reject("stageChanged", "OCR 暂存身份无法核对，已保留。") }
            return nil
        }
        let directory = try ScreenshotGaoPrivateIO.childDirectory(parent, name, requirePrivate: true)
        guard try sameFile(named: name, in: parent, as: directory.statValue()) else {
            throw ScreenshotGaoActionContract.reject("stageChanged", "OCR 暂存身份无法核对，已保留。")
        }
        return directory
    }

    private static func verifiedFiles(in directory: ScreenshotGaoFixedFD, names: Set<String>, expected: [String: ScreenshotGaoActionItem]) throws -> [(String, stat)] {
        try names.sorted().map { name in
            guard let item = expected[name] else { throw ScreenshotGaoActionContract.reject("stageChanged", "OCR 暂存含未知文件，已保留。") }
            let descriptor = try ScreenshotGaoPrivateIO.regular(directory, components: [name])
            let status = try descriptor.statValue()
            guard status.st_mode & 0o077 == 0 else { throw ScreenshotGaoActionContract.reject("stageChanged", "OCR 暂存权限已改变，已保留。") }
            try ScreenshotGaoPrivateIO.verify(descriptor, item: item)
            return (name, status)
        }
    }

    private static func unlinkVerified(_ files: [(String, stat)], in directory: ScreenshotGaoFixedFD) -> Bool {
        guard files.allSatisfy({ sameFile(named: $0.0, in: directory, as: $0.1) }) else { return false }
        for (name, status) in files {
            guard sameFile(named: name, in: directory, as: status), unlinkat(directory.value, name, 0) == 0 else { return false }
        }
        return true
    }

    private static func sameFile(named name: String, in directory: ScreenshotGaoFixedFD, as expected: stat) -> Bool {
        var named = stat()
        return fstatat(directory.value, name, &named, AT_SYMLINK_NOFOLLOW) == 0 && ScreenshotGaoPrivateIO.unchanged(expected, named)
    }

    private static func removeDirectory(_ directory: ScreenshotGaoFixedFD, in parent: ScreenshotGaoFixedFD, name: String) -> Bool {
        ScreenshotGaoSavedPackage.stillNamed(directory, in: parent, name: name) &&
        unlinkat(parent.value, name, AT_REMOVEDIR) == 0 && fsync(parent.value) == 0
    }
}
