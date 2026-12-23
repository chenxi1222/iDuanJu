import Foundation

/// 抖音 a_bogus 请求签名（分类房间接口必需，无签名返回空 body）。
///
/// 移植自 PureLive `abogus.dart` + `douyin_utils.dart`
/// buildRequestUrl；算法先忠实翻译成 Python 并实测服务端接受
/// （分类接口无签名 0 字节、带签名返回 15 间房），再照 Python 版
/// 写成 Swift。注意 Dart String 在这里当字节串用，全程 [UInt8]，
/// 只有喂 SM3 的 query/body/base64-UA 是真文本。
/// SM3 为标准 GB/T 32905（与 dart_sm 互换，服务端已验证）。
enum DouyinABogus {

    /// 按 buildRequestUrl 组装签名 URL：原参数顺序不变，覆写已有键
    /// 不挪位，新键 compress/msToken 依次追加；签名串与实际发送的
    /// query 逐字节一致，a_bogus 未编码直接拼在末尾。
    static func signedURL(base: String, params: [(String, String)], userAgent: String) -> String {
        var pairs = params
        func set(_ key: String, _ value: String) {
            if let i = pairs.firstIndex(where: { $0.0 == key }) {
                pairs[i].1 = value
            } else {
                pairs.append((key, value))
            }
        }
        set("aid", "6383")
        set("compress", "gzip")
        set("device_platform", "web")
        set("browser_language", "zh-CN")
        set("browser_platform", "Win32")
        set("browser_name", "Edge")
        set("browser_version", "125.0.0.0")
        if !pairs.contains(where: { $0.0 == "msToken" }) {
            pairs.append(("msToken", msToken()))
        }
        let query = pairs.map { "\(enc($0.0))=\(enc($0.1))" }.joined(separator: "&")
        return "\(base)?\(query)&a_bogus=\(generate(query: query, userAgent: userAgent))"
    }

    /// Dart Uri(queryParameters:) 等价编码：非保留字符百分号编码，
    /// msToken 里的 `=` 编成 %3D。
    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func msToken() -> String {
        let base = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789=")
        return String((0..<184).map { _ in base[Int.random(in: 0..<base.count)] })
    }

    // MARK: - 签名主体

    private static let alphabet0 = Array("Dkdpgh2ZmsQB80/MfvV36XI1R45-WUAlEixNLwoqYTOPuzKFjJnry79HbGcaStCe")
    private static let alphabet1 = Array("ckdp1h4ZKsUB80/Mfvw36XIgR25+WQAlEi7NLboqYTOPuzmFjJnryx9HVGDaStCe")

    private static let bigArray: [Int] = [
        121, 243, 55, 234, 103, 36, 47, 228, 30, 231, 106, 6, 115, 95, 78, 101,
        250, 207, 198, 50, 139, 227, 220, 105, 97, 143, 34, 28, 194, 215, 18, 100,
        159, 160, 43, 8, 169, 217, 180, 120, 247, 45, 90, 11, 27, 197, 46, 3,
        84, 72, 5, 68, 62, 56, 221, 75, 144, 79, 73, 161, 178, 81, 64, 187,
        134, 117, 186, 118, 16, 241, 130, 71, 89, 147, 122, 129, 65, 40, 88, 150,
        110, 219, 199, 255, 181, 254, 48, 4, 195, 248, 208, 32, 116, 167, 69, 201,
        17, 124, 125, 104, 96, 83, 80, 127, 236, 108, 154, 126, 204, 15, 20, 135,
        112, 158, 13, 1, 188, 164, 210, 237, 222, 98, 212, 77, 253, 42, 170, 202,
        26, 22, 29, 182, 251, 10, 173, 152, 58, 138, 54, 141, 185, 33, 157, 31,
        252, 132, 233, 235, 102, 196, 191, 223, 240, 148, 39, 123, 92, 82, 128, 109,
        57, 24, 38, 113, 209, 245, 2, 119, 153, 229, 189, 214, 230, 174, 232, 63,
        52, 205, 86, 140, 66, 175, 111, 171, 246, 133, 238, 193, 99, 60, 74, 91,
        225, 51, 76, 37, 145, 211, 166, 151, 213, 206, 0, 200, 244, 176, 218, 44,
        184, 172, 49, 216, 93, 168, 53, 21, 183, 41, 67, 85, 224, 155, 226, 242,
        87, 177, 146, 70, 190, 12, 162, 19, 137, 114, 25, 165, 163, 192, 23, 59,
        9, 94, 179, 107, 35, 7, 142, 131, 239, 203, 149, 136, 61, 249, 14, 156,
    ]
    private static let sortIndex: [Int] = [
        18, 20, 52, 26, 30, 34, 58, 38, 40, 53, 42, 21, 27, 54, 55, 31,
        35, 57, 39, 41, 43, 22, 28, 32, 60, 36, 23, 29, 33, 37, 44, 45,
        59, 46, 47, 48, 49, 50, 24, 25, 65, 66, 70, 71,
    ]
    private static let sortIndex2: [Int] = [
        18, 20, 26, 30, 34, 38, 40, 42, 21, 27, 31, 35, 39, 41, 43, 22,
        28, 32, 36, 23, 29, 33, 37, 44, 45, 46, 47, 48, 49, 50, 24, 25,
        52, 53, 54, 55, 57, 58, 59, 60, 65, 66, 70, 71,
    ]

    private static func generate(query: String, userAgent: String) -> String {
        var abDir: [Int: Int] = [8: 3, 18: 44, 66: 0, 69: 0, 70: 0, 71: 0]
        let start = Int64(Date().timeIntervalSince1970 * 1000)
        // 盐 "cus" 只加在字符串上：array1 = SM3(SM3(query+"cus"))，
        // 第二层对字节列表不加盐；array3 单层无盐。
        let array1 = sm3(paramsToArray(query))
        let array2 = sm3(paramsToArray(""))
        let array3 = sm3(Array(base64Encode(rc4(key: [0, 1, 14], text: userAgent),
                                            alphabet: alphabet1).utf8))
        let end = Int64(Date().timeIntervalSince1970 * 1000)

        abDir[20] = Int((start >> 24) & 255)
        abDir[21] = Int((start >> 16) & 255)
        abDir[22] = Int((start >> 8) & 255)
        abDir[23] = Int(start & 255)
        abDir[24] = 0 // jsShiftRight(start, 32) 恒为 0（Dart 语义，勿改 JS）
        abDir[25] = 0

        let options = [0, 1, 14]
        abDir[26] = (options[0] >> 24) & 255
        abDir[27] = (options[0] >> 16) & 255
        abDir[28] = (options[0] >> 8) & 255
        abDir[29] = options[0] & 255
        abDir[30] = (options[1] / 256) & 255
        abDir[31] = (options[1] % 256) & 255
        abDir[32] = (options[1] >> 24) & 255
        abDir[33] = (options[1] >> 16) & 255
        abDir[34] = (options[2] >> 24) & 255
        abDir[35] = (options[2] >> 16) & 255
        abDir[36] = (options[2] >> 8) & 255
        abDir[37] = options[2] & 255

        abDir[38] = Int(array1[21]); abDir[39] = Int(array1[22])
        abDir[40] = Int(array2[21]); abDir[41] = Int(array2[22])
        abDir[42] = Int(array3[23]); abDir[43] = Int(array3[24])

        abDir[44] = Int((end >> 24) & 255)
        abDir[45] = Int((end >> 16) & 255)
        abDir[46] = Int((end >> 8) & 255)
        abDir[47] = Int(end & 255)
        abDir[48] = abDir[8]
        abDir[49] = 0
        abDir[50] = 0

        // pageId = 0
        for i in 51...55 { abDir[i] = 0 }
        let aid = 6383
        abDir[56] = aid
        abDir[57] = aid & 255
        abDir[58] = (aid >> 8) & 255
        abDir[59] = (aid >> 16) & 255
        abDir[60] = (aid >> 24) & 255

        let fingerprint = generateFingerprint()
        abDir[64] = fingerprint.count
        abDir[65] = fingerprint.count

        var sorted = sortIndex.map { abDir[$0] ?? 0 }
        var abXor = 0
        for (index, i) in sortIndex2.enumerated() {
            if index == 0 { abXor = abDir[i] ?? 0 } else { abXor ^= abDir[i] ?? 0 }
        }
        sorted += fingerprint.utf8.map { Int($0) }
        sorted.append(abXor)

        let bytes = generateRandomBytes() + transformBytes(sorted)
        return abogusEncode(bytes, alphabet: alphabet0)
    }

    private static func paramsToArray(_ param: String) -> [UInt8] {
        sm3(Array((param + "cus").utf8))
    }

    /// S 盒原地变异，每次签名用全新副本。
    private static func transformBytes(_ bytesList: [Int]) -> [UInt8] {
        var big = bigArray
        var result: [UInt8] = []
        var indexB = big[1]
        var initialValue = 0
        var valueE = 0
        for (index, charValue) in bytesList.enumerated() {
            var sumInitial: Int
            if index == 0 {
                initialValue = big[indexB]
                sumInitial = indexB + initialValue
                big[1] = initialValue
                big[indexB] = indexB
            } else {
                sumInitial = initialValue + valueE
            }
            sumInitial %= big.count
            result.append(UInt8(truncatingIfNeeded: charValue ^ big[sumInitial]))

            valueE = big[(index + 2) % big.count]
            sumInitial = (indexB + valueE) % big.count
            initialValue = big[sumInitial]
            big[sumInitial] = big[(index + 2) % big.count]
            big[(index + 2) % big.count] = initialValue
            indexB = sumInitial
        }
        return result
    }

    /// 8 位组 -> 6 位组自定义字母表 base64，尾部 `=` 填充。
    private static func base64Encode(_ data: [UInt8], alphabet: [Character]) -> String {
        var binary = ""
        binary.reserveCapacity(data.count * 8)
        for c in data {
            let bits = String(c, radix: 2)
            binary += String(repeating: "0", count: 8 - bits.count) + bits
        }
        let padding = (6 - binary.count % 6) % 6
        binary += String(repeating: "0", count: padding)
        var out = ""
        var i = binary.startIndex
        while i < binary.endIndex {
            let j = binary.index(i, offsetBy: 6)
            let value = Int(binary[i..<j], radix: 2) ?? 0
            out.append(alphabet[value])
            i = j
        }
        return out + String(repeating: "=", count: padding / 2)
    }

    private static func abogusEncode(_ data: [UInt8], alphabet: [Character]) -> String {
        var out: [Character] = []
        var i = 0
        while i < data.count {
            let n: Int
            if i + 2 < data.count {
                n = (Int(data[i]) << 16) | (Int(data[i + 1]) << 8) | Int(data[i + 2])
            } else if i + 1 < data.count {
                n = (Int(data[i]) << 16) | (Int(data[i + 1]) << 8)
            } else {
                n = Int(data[i]) << 16
            }
            for (shift, mask) in [(18, 0xFC0000), (12, 0x03F000), (6, 0x0FC0), (0, 0x3F)] {
                if shift == 6 && i + 1 >= data.count { break }
                if shift == 0 && i + 2 >= data.count { break }
                out.append(alphabet[(n & mask) >> shift])
            }
            i += 3
        }
        return String(out) + String(repeating: "=", count: (4 - out.count % 4) % 4)
    }

    private static func rc4(key: [UInt8], text: String) -> [UInt8] {
        var s = Array(0...255)
        var j = 0
        for i in 0..<256 {
            j = (j + s[i] + Int(key[i % key.count])) % 256
            s.swapAt(i, j)
        }
        var i = 0
        j = 0
        var out: [UInt8] = []
        for char in text.utf8 {
            i = (i + 1) % 256
            j = (j + s[i]) % 256
            s.swapAt(i, j)
            out.append(char ^ UInt8(s[(s[i] + s[j]) % 256]))
        }
        return out
    }

    /// 12 字节随机前缀：每 4 字节源于一个 nextInt(10000)，
    /// 靠 &170/&85 掩码形成固定比特位模式，服务端只验模式。
    private static func generateRandomBytes() -> [UInt8] {
        var out: [UInt8] = []
        for _ in 0..<3 {
            let rd = Int.random(in: 0..<10000)
            out.append(UInt8(((rd & 255) & 170) | 1))
            out.append(UInt8(((rd & 255) & 85) | 2))
            out.append(UInt8((((rd & 0xFFFFFFFF) >> 8) & 170) | 5))
            out.append(UInt8((((rd & 0xFFFFFFFF) >> 8) & 85) | 40))
        }
        return out
    }

    private static func generateFingerprint() -> String {
        let innerW = Int.random(in: 1024...1920)
        let innerH = Int.random(in: 768...1080)
        let outerW = innerW + Int.random(in: 24...32)
        let outerH = innerH + Int.random(in: 75...90)
        let screenY = [0, 30].randomElement() ?? 0
        let sizeW = Int.random(in: 1024...1920)
        let sizeH = Int.random(in: 768...1080)
        let availW = Int.random(in: 1280...1920)
        let availH = Int.random(in: 800...1080)
        return "\(innerW)|\(innerH)|\(outerW)|\(outerH)|0|\(screenY)|0|0|" +
               "\(sizeW)|\(sizeH)|\(availW)|\(availH)|" +
               "\(innerW)|\(innerH)|24|24|Win32"
    }

    // MARK: - SM3 (GB/T 32905)

    static func sm3(_ input: [UInt8]) -> [UInt8] {
        var msg = input
        let bitLength = UInt64(input.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            msg.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift)))
        }
        var v: [UInt32] = [0x7380166f, 0x4914b2b9, 0x172442d7, 0xda8a0600,
                           0xa96f30bc, 0x163138aa, 0xe38dee4d, 0xb0fb0e4e]
        func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 {
            (x << n) | (x >> (32 - n))
        }
        func p0(_ x: UInt32) -> UInt32 { x ^ rotl(x, 9) ^ rotl(x, 17) }
        func p1(_ x: UInt32) -> UInt32 { x ^ rotl(x, 15) ^ rotl(x, 23) }

        for blockStart in stride(from: 0, to: msg.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 68)
            for i in 0..<16 {
                let o = blockStart + i * 4
                w[i] = (UInt32(msg[o]) << 24) | (UInt32(msg[o + 1]) << 16) |
                       (UInt32(msg[o + 2]) << 8) | UInt32(msg[o + 3])
            }
            for j in 16..<68 {
                w[j] = p1(w[j - 16] ^ w[j - 9] ^ rotl(w[j - 3], 15)) ^
                       rotl(w[j - 13], 7) ^ w[j - 6]
            }
            var a = v[0], b = v[1], c = v[2], d = v[3]
            var e = v[4], f = v[5], g = v[6], h = v[7]
            for j in 0..<64 {
                let tj: UInt32 = j < 16 ? 0x79cc4519 : 0x7a879d8a
                let ss1 = rotl(rotl(a, 12) &+ e &+ rotl(tj, UInt32(j % 32)), 7)
                let ss2 = ss1 ^ rotl(a, 12)
                let ff: UInt32 = j < 16 ? (a ^ b ^ c) : ((a & b) | (a & c) | (b & c))
                let gg: UInt32 = j < 16 ? (e ^ f ^ g) : ((e & f) | (~e & g))
                let tt1 = ff &+ d &+ ss2 &+ (w[j] ^ w[j + 4])
                let tt2 = gg &+ h &+ ss1 &+ w[j]
                d = c
                c = rotl(b, 9)
                b = a
                a = tt1
                h = g
                g = rotl(f, 19)
                f = e
                e = p0(tt2)
            }
            v = [v[0] ^ a, v[1] ^ b, v[2] ^ c, v[3] ^ d,
                 v[4] ^ e, v[5] ^ f, v[6] ^ g, v[7] ^ h]
        }
        var out: [UInt8] = []
        for word in v {
            out.append(UInt8(truncatingIfNeeded: word >> 24))
            out.append(UInt8(truncatingIfNeeded: word >> 16))
            out.append(UInt8(truncatingIfNeeded: word >> 8))
            out.append(UInt8(truncatingIfNeeded: word))
        }
        return out
    }
}
