import Foundation

/// 一轮传输的规划结果（规格见「读取与增量下载」「写入与增量上传」）。
struct Sync2TransferPlan: Equatable, Sendable {
    var uploads: [Sync2Segment]
    var downloads: [Sync2Segment]
    var manifestPut: Bool
}

/// 纯逻辑的增量规划，与网络无关；三端共用 `shared/sync/sync-v2-cases.json` 覆盖。
enum Sync2Planner {
    /// - Parameters:
    ///   - remote: 当前远端 manifest 的三段描述符；没有 manifest 时为 nil。
    ///   - local: 本轮待上传的三段描述符；只下载的路径为 nil。
    ///   - cached: 本地缓存已具备的段哈希。
    static func plan(remote: [Sync2Segment: Sync2SegmentInfo]?,
                     local: [Sync2Segment: Sync2SegmentInfo]?,
                     cached: Set<String>) -> Sync2TransferPlan {
        let downloads = Sync2Segment.allCases.filter { segment in
            guard let info = remote?[segment] else { return false }
            return !cached.contains(info.sha256)
        }
        let uploads = Sync2Segment.allCases.filter { segment in
            guard let info = local?[segment] else { return false }
            return remote?[segment]?.sha256 != info.sha256
        }
        return Sync2TransferPlan(uploads: uploads, downloads: downloads, manifestPut: !uploads.isEmpty)
    }

    /// 两代保留：`P` 引用但新当前 `N` 与更新前当前 `C` 都不引用的 blob 可以删除。
    static func blobsToDelete(previous: [Sync2Segment: Sync2SegmentInfo],
                              current: [Sync2Segment: Sync2SegmentInfo]?,
                              merged: [Sync2Segment: Sync2SegmentInfo]) -> [String] {
        var keep = Set(merged.values.map(\.sha256))
        if let current { keep.formUnion(current.values.map(\.sha256)) }
        return Set(previous.values.map(\.sha256)).subtracting(keep).sorted()
    }
}
