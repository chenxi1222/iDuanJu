import Foundation
import Compression

/// XMLTV programme guide for 电视直播. Default is the yang-1989
/// playlist's own x-tvg-url (epg.xml.gz); epg.112114.xyz +
/// epg.51zmt.top merge in only as fallback fill for missing channels
/// (yang host is behind Cloudflare and 403s some networks).
struct LiveProgramme: Hashable {
    let start: Date
    let stop: Date
    let title: String
}

enum LiveEPG {
    static let defaultURL = "https://iptv.yang-1989.xyz/epg.xml.gz"
    static let fallbackURL = "https://epg.112114.xyz/pp.xml.gz"
    static let supplementURL = "http://epg.51zmt.top:8000/e.xml"
    static let urlDefaultsKey = "stv.live.epgURL"

    /// Normalized channel key for matching playlist names to EPG names:
    /// "CCTV-1 高清" / "cctv1hd" / "CCTV1综合" all collapse close enough.
    static func normalize(_ raw: String) -> String {
        var s = raw.lowercased().filter { $0.isLetter || $0.isNumber }
        for junk in ["高清", "超清", "标清", "hd", "4k", "频道"] {
            s = s.replacingOccurrences(of: junk, with: "")
        }
        return s
    }

    static func fetch(_ urlString: String) async -> [String: [LiveProgramme]] {
        var raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        // Old stored defaults (aptv / 112114) now map to the yang guide.
        if raw.isEmpty || raw.contains("epg.aptv.app") || raw.contains("epg.112114.xyz") {
            raw = defaultURL
        }
        var candidates = [raw]
        if raw != defaultURL { candidates.append(defaultURL) }
        candidates.append(fallbackURL)
        candidates.append(supplementURL)
        // Merge sources: first source wins per channel, later sources
        // only fill channels the earlier ones lack (e.g. CCTV1).
        var merged: [String: [LiveProgramme]] = [:]
        for candidate in candidates {
            guard let url = URL(string: candidate),
                  ["https", "http"].contains(url.scheme ?? "") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 30
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: req),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { continue }
            let xml = candidate.hasSuffix(".gz") ? gunzip(data) : data
            guard let xml, !xml.isEmpty else { continue }
            for (key, list) in parse(xml) where merged[key] == nil {
                merged[key] = list
            }
        }
        return merged
    }

    // Shared cache so the channel list and the player guide page
    // don't each re-download the guide.
    private static var cache: (at: Date, url: String, value: [String: [LiveProgramme]])?
    static func cachedFetch(_ urlString: String) async -> [String: [LiveProgramme]] {
        if let cache, cache.url == urlString,
           Date().timeIntervalSince(cache.at) < 1800, !cache.value.isEmpty {
            return cache.value
        }
        let value = await fetch(urlString)
        if !value.isEmpty { cache = (Date(), urlString, value) }
        return value
    }

    /// Whole-day programme list for one channel (player 节目单 page).
    static func dayProgrammes(in epg: [String: [LiveProgramme]],
                              tvgName: String, name: String,
                              on day: Date) -> [LiveProgramme] {
        for candidate in [tvgName, name] where !candidate.isEmpty {
            guard let list = epg[normalize(candidate)] else { continue }
            let rows = list.filter { Calendar.current.isDate($0.start, inSameDayAs: day) }
            if !rows.isEmpty { return rows }
        }
        return []
    }

    /// gzip -> raw deflate via Compression (strip 10-byte header + 8-byte trailer,
    /// honouring FEXTRA/FNAME/FCOMMENT/FHCRC header flags).
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
            return data // not gzipped; maybe server already decoded it
        }
        var offset = 10
        let flags = bytes[3]
        if flags & 0x04 != 0 { // FEXTRA
            guard offset + 2 <= bytes.count else { return nil }
            offset += 2 + Int(bytes[offset]) + Int(bytes[offset + 1]) << 8
        }
        if flags & 0x08 != 0 { // FNAME
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 } // FHCRC
        guard offset < bytes.count - 8 else { return nil }
        let deflate = Data(bytes[offset..<(bytes.count - 8)])
        let capacity = max(deflate.count * 24, 8 << 20) // pp.xml is ~13x its gz
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { dst -> Int in
            deflate.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, capacity, srcBase, deflate.count,
                                                 nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        out.count = written
        return out
    }

    static func parse(_ data: Data) -> [String: [LiveProgramme]] {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        // Only keep programmes around now (yesterday..tomorrow) to bound memory.
        let lo = Date().addingTimeInterval(-86400)
        let hi = Date().addingTimeInterval(2 * 86400)
        var out: [String: [LiveProgramme]] = [:]
        for (key, list) in delegate.programmes {
            let kept = list.filter { $0.stop > lo && $0.start < hi }
                .sorted { $0.start < $1.start }
            if !kept.isEmpty { out[key] = kept }
        }
        return out
    }

    /// Current + next programme for a channel, matched by tvg-name then name.
    static func nowNext(in epg: [String: [LiveProgramme]],
                        tvgName: String, name: String,
                        at now: Date = Date()) -> (now: LiveProgramme?, next: LiveProgramme?) {
        for candidate in [tvgName, name] where !candidate.isEmpty {
            guard let list = epg[normalize(candidate)] else { continue }
            let current = list.last { $0.start <= now && now < $0.stop }
            let next = list.first { $0.start > now }
            if current != nil || next != nil { return (current, next) }
        }
        return (nil, nil)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var programmes: [String: [LiveProgramme]] = [:]
        private var channelNames: [String: String] = [:] // id -> normalized display-name
        private var currentChannelId: String?
        private var inDisplayName = false
        private var text = ""
        private var progChannel: String?
        private var progStart: Date?
        private var progStop: Date?
        private var inTitle = false
        private var progTitle = ""

        private static let formatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMddHHmmss Z"
            return f
        }()

        private func date(_ raw: String?) -> Date? {
            guard var s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
            if !s.contains(" ") { s += " +0800" }
            return Self.formatter.date(from: s)
        }

        func parser(_ parser: XMLParser, didStartElement element: String,
                    namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            text = ""
            switch element {
            case "channel":
                currentChannelId = attributes["id"]
            case "display-name":
                inDisplayName = currentChannelId != nil
            case "programme":
                progChannel = attributes["channel"]
                progStart = date(attributes["start"])
                progStop = date(attributes["stop"])
                progTitle = ""
            case "title":
                inTitle = progChannel != nil
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement element: String,
                    namespaceURI: String?, qualifiedName: String?) {
            switch element {
            case "display-name" where inDisplayName:
                if let id = currentChannelId {
                    channelNames[id] = LiveEPG.normalize(text)
                    // Also index by raw id (often equals tvg-name, e.g. CCTV1).
                    if channelNames[id]?.isEmpty ?? true {
                        channelNames[id] = LiveEPG.normalize(id)
                    }
                }
                inDisplayName = false
            case "channel":
                currentChannelId = nil
            case "title" where inTitle:
                progTitle = text.trimmingCharacters(in: .whitespacesAndNewlines)
                inTitle = false
            case "programme":
                if let ch = progChannel, let start = progStart, !progTitle.isEmpty {
                    let stop = progStop ?? start.addingTimeInterval(3600)
                    let key = channelNames[ch] ?? LiveEPG.normalize(ch)
                    if !key.isEmpty {
                        programmes[key, default: []].append(
                            LiveProgramme(start: start, stop: stop, title: progTitle))
                    }
                    // Also index under normalized id when it differs (tvg-id match).
                    let idKey = LiveEPG.normalize(ch)
                    if idKey != key, !idKey.isEmpty {
                        programmes[idKey, default: []].append(
                            LiveProgramme(start: start, stop: stop, title: progTitle))
                    }
                }
                progChannel = nil; progStart = nil; progStop = nil; progTitle = ""
            default:
                break
            }
            text = ""
        }
    }
}
