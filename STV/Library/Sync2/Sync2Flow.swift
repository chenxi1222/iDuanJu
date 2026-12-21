import Foundation

/// 一次读取得到的远端状态：v2 manifest（可含前一代）或回退的 v1 归档。
struct Sync2RemoteState: Sendable {
    enum Source: Sendable {
        case v2
        case v1
        case none
    }

    let source: Source
    /// v1 等价归档字节；只有 manifest 可用时为 nil（例如「仅上传」不下载段）。
    let archive: Data?
    let manifest: Sync2Manifest?
    let previous: Sync2Manifest?
    let etag: String?
}

/// 同步 v2 的读写编排：只在 `sync2/` 下做增量传输，v1 文件只读。
struct Sync2Flow {
    let transport: any WebDAVTransport
    let cache: Sync2Cache

    // MARK: 读取

    /// 读取当前 manifest 并按需下载缺失段；manifest 404 时回退 v1。
    func read(_ target: WebDAVSync.Target) async throws -> Sync2RemoteState {
        guard let manifestFile = try await transport.get(target, path: Sync2Manifest.currentPath) else {
            return try await readLegacy(target)
        }
        let manifest = try Sync2Manifest.decode(manifestFile.data)
        let previous = try await readPrevious(target)
        let archive = try await assemble(target, manifest)
        return Sync2RemoteState(source: .v2, archive: archive, manifest: manifest, previous: previous, etag: manifestFile.etag)
    }

    private func readLegacy(_ target: WebDAVSync.Target) async throws -> Sync2RemoteState {
        guard let file = try await transport.get(target) else {
            return Sync2RemoteState(source: .none, archive: nil, manifest: nil, previous: nil, etag: nil)
        }
        guard AppBackup.isBackupData(file.data) else { throw Sync2Error.corrupt("云端同步文件格式不正确") }
        return Sync2RemoteState(source: .v1, archive: file.data, manifest: nil, previous: nil, etag: file.etag)
    }

    /// 前一代只用于清理，损坏或缺失都不影响本轮。
    private func readPrevious(_ target: WebDAVSync.Target) async throws -> Sync2Manifest? {
        guard let file = try await transport.get(target, path: Sync2Manifest.previousPath) else { return nil }
        return try? Sync2Manifest.decode(file.data)
    }

    /// 三段全部校验成功后重建归档，任一段失败都抛错（禁止恢复半份归档）。
    private func assemble(_ target: WebDAVSync.Target, _ manifest: Sync2Manifest) async throws -> Data {
        guard let infos = manifest.infos else { throw Sync2Error.corrupt("manifest 段名不完整") }
        var segments: [Sync2Segment: Data] = [:]
        for segment in Sync2Segment.allCases {
            guard let info = infos[segment] else { throw Sync2Error.corrupt("缺少段 \(segment.rawValue)") }
            segments[segment] = try await segmentData(target, segment, info)
        }
        return try Sync2Archive.join(segments)
    }

    private func segmentData(_ target: WebDAVSync.Target, _ segment: Sync2Segment,
                             _ info: Sync2SegmentInfo) async throws -> Data {
        if let cached = cache.load(info) { return cached }
        let path = Sync2Manifest.blobPath(info.sha256)
        guard let file = try await transport.get(target, path: path) else {
            throw Sync2Error.corrupt("缺少段 \(segment.rawValue) 的数据")
        }
        let raw = try Sync2Codec.inflate(file.data, limit: Sync2FileSet.maxBytes)
        guard raw.count == info.bytes, Sync2Codec.sha256(raw) == info.sha256 else {
            throw Sync2Error.corrupt("段 \(segment.rawValue) 校验失败")
        }
        cache.store(raw, sha256: info.sha256)
        return raw
    }

    // MARK: 写入

    /// 增量上传；三段描述符全部相同时不做任何 PUT。返回可被读回的归档字节（供写基线）。
    func write(_ target: WebDAVSync.Target, remote: Sync2RemoteState?, archive data: Data) async throws -> Data {
        let archive = try AppBackup.decodeArchive(data)
        let remoteArchive = remote?.archive.flatMap { try? AppBackup.decodeArchive($0) }
        let segments = try Sync2Archive.split(Sync2Archive.stabilize(archive, remote: remoteArchive))
        let infos = Self.descriptors(segments)
        let plan = Sync2Planner.plan(remote: remote?.manifest?.infos, local: infos, cached: [])
        if !(plan.uploads.isEmpty && remote?.manifest != nil) {
            try await upload(target, plan: plan, segments: segments, remote: remote)
        }
        return try Sync2Archive.join(segments)
    }

    private static func descriptors(_ segments: [Sync2Segment: Data]) -> [Sync2Segment: Sync2SegmentInfo] {
        Dictionary(uniqueKeysWithValues: segments.map { ($0.key, Sync2SegmentInfo(data: $0.value)) })
    }

    private func upload(_ target: WebDAVSync.Target, plan: Sync2TransferPlan,
                        segments: [Sync2Segment: Data], remote: Sync2RemoteState?) async throws {
        let infos = Self.descriptors(segments)
        let manifest = Sync2Manifest(infos)
        try? await transport.ensureCollection(target, path: Sync2Manifest.folderName)
        try? await transport.ensureCollection(target, path: blobFolder)
        for segment in plan.uploads {
            try await putBlob(target, segment, segments: segments, infos: infos)
        }
        if let current = remote?.manifest {
            try await transport.put(target, path: Sync2Manifest.previousPath,
                                    data: try current.encode(), condition: .unconditional)
        }
        try await transport.put(target, path: Sync2Manifest.currentPath,
                                data: try manifest.encode(), condition: Self.condition(for: remote))
        await cleanup(target, previous: remote?.previous, current: remote?.manifest, merged: infos)
    }

    private func putBlob(_ target: WebDAVSync.Target, _ segment: Sync2Segment,
                         segments: [Sync2Segment: Data], infos: [Sync2Segment: Sync2SegmentInfo]) async throws {
        guard let info = infos[segment], let raw = segments[segment] else { return }
        cache.store(raw, sha256: info.sha256)
        let blob = try Sync2Codec.deflate(raw)
        try await transport.put(target, path: Sync2Manifest.blobPath(info.sha256), data: blob, condition: .unconditional)
    }

    /// 当前 manifest 是唯一提交点：有强 ETag 用 `If-Match`，首次创建用 `If-None-Match: *`。
    private static func condition(for remote: Sync2RemoteState?) -> WebDAVPutCondition {
        guard let remote, remote.manifest != nil else { return .ifNoneMatch }
        return remote.etag.map(WebDAVPutCondition.ifMatch) ?? .unconditional
    }

    /// 提交成功后清理前一代孤儿 blob；失败不回滚，也不影响后续同步。
    private func cleanup(_ target: WebDAVSync.Target, previous: Sync2Manifest?,
                         current: Sync2Manifest?, merged: [Sync2Segment: Sync2SegmentInfo]) async {
        let previousInfos = previous?.infos
        if let previousInfos {
            let orphans = Sync2Planner.blobsToDelete(previous: previousInfos, current: current?.infos, merged: merged)
            for sha in orphans {
                try? await transport.delete(target, path: Sync2Manifest.blobPath(sha))
            }
        }
        var keep = Set(merged.values.map(\.sha256))
        keep.formUnion(current?.infos?.values.map(\.sha256) ?? [])
        keep.formUnion(previousInfos?.values.map(\.sha256) ?? [])
        cache.prune(keeping: keep)
    }

    private var blobFolder: String {
        "\(Sync2Manifest.folderName)/\(Sync2Manifest.blobsFolderName)"
    }
}
