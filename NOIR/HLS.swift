import Foundation
import CommonCrypto

/// Port of hls.dart. Minimal HLS (RFC 8216) parsing for downloads:
/// master variants, media segments, EXT-X-KEY AES-128, EXT-X-MAP
/// (fMP4 init) and EXT-X-MEDIA-SEQUENCE. Pure functions.

struct HlsVariant {
    let uri: URL
    var bandwidth = 0
    var height = 0
}

struct HlsKey {
    let uri: URL
    /// Explicit IV from the playlist, nil = media sequence number.
    let iv: Data?
}

struct HlsSegment {
    let uri: URL
    let sequence: Int
    let key: HlsKey?
    /// (offset, length) from EXT-X-BYTERANGE, nil = whole resource.
    let byteRange: (offset: Int, length: Int)?
}

struct HlsMedia {
    let segments: [HlsSegment]
    /// EXT-X-MAP init segment (fMP4); nil for MPEG-TS playlists.
    let mapUri: URL?
    var isFmp4: Bool { mapUri != nil }
}

enum HlsError: Error, CustomStringConvertible {
    case unsupportedEncryption(String)
    case decryptFailed
    var description: String {
        switch self {
        case .unsupportedEncryption(let m): return "Unsupported HLS encryption: \(m)"
        case .decryptFailed: return "HLS segment decryption failed"
        }
    }
}

enum HLS {
    static func isMasterPlaylist(_ text: String) -> Bool {
        text.contains("#EXT-X-STREAM-INF")
    }

    private static func attrs(_ line: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let colon = line.firstIndex(of: ":") else { return out }
        let body = String(line[line.index(after: colon)...])
        guard let re = try? NSRegularExpression(pattern: #"([A-Z0-9-]+)=("[^"]*"|[^,]*)"#)
        else { return out }
        let ns = body as NSString
        for m in re.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            var v = ns.substring(with: m.range(at: 2))
            if v.hasPrefix("\"") && v.hasSuffix("\"") && v.count >= 2 {
                v = String(v.dropFirst().dropLast())
            }
            out[ns.substring(with: m.range(at: 1))] = v
        }
        return out
    }

    static func parseMaster(_ text: String, base: URL) -> [HlsVariant] {
        var variants: [HlsVariant] = []
        var pending: [String: String]?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pending = attrs(line)
            } else if !line.isEmpty, !line.hasPrefix("#"), let p = pending {
                let res = p["RESOLUTION"] ?? ""
                let h = res.contains("x") ? Int(res.split(separator: "x").last ?? "") ?? 0 : 0
                if let uri = URL(string: line, relativeTo: base)?.absoluteURL {
                    variants.append(HlsVariant(
                        uri: uri,
                        bandwidth: Int(p["BANDWIDTH"] ?? "") ?? 0,
                        height: h))
                }
                pending = nil
            }
        }
        return variants
    }

    /// Quality setting: high = best variant, low = smallest, auto = best
    /// at or below 720p (falls back to smallest above / best overall).
    /// Dart's auto fallback is `sorted.last` when nothing is <= 720p
    /// (including all heights unknown); kept exactly.
    static func pickVariant(_ variants: [HlsVariant], quality: String) -> HlsVariant {
        let sorted = variants.sorted {
            $0.height != $1.height ? $0.height < $1.height : $0.bandwidth < $1.bandwidth
        }
        switch quality {
        case "low": return sorted.first!
        case "high": return sorted.last!
        default:
            return sorted.last(where: { $0.height > 0 && $0.height <= 720 }) ?? sorted.last!
        }
    }

    private static func parseIv(_ hex: String?) -> Data? {
        guard var h = hex?.trimmingCharacters(in: .whitespaces) else { return nil }
        if h.hasPrefix("0x") || h.hasPrefix("0X") { h = String(h.dropFirst(2)) }
        if h.count % 2 == 1 { h = "0" + h }
        var bytes: [UInt8] = []
        var i = h.startIndex
        while i < h.endIndex {
            let j = h.index(i, offsetBy: 2)
            bytes.append(UInt8(h[i..<j], radix: 16) ?? 0)
            i = j
        }
        var out = Data(count: 16)
        let src = bytes.count > 16 ? Array(bytes.suffix(16)) : bytes
        out.replaceSubrange((16 - src.count)..<16, with: src)
        return out
    }

    static func parseMedia(_ text: String, base: URL) throws -> HlsMedia {
        var segments: [HlsSegment] = []
        var mapUri: URL?
        var key: HlsKey?
        var sequence = 0
        var byteRange: (offset: Int, length: Int)?
        var nextRangeOffset = 0
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(line.split(separator: ":").last?
                    .trimmingCharacters(in: .whitespaces) ?? "") ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = attrs(line)["URI"] {
                    mapUri = URL(string: uri, relativeTo: base)?.absoluteURL
                }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let a = attrs(line)
                let method = (a["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    key = nil
                } else if method == "AES-128", let uri = a["URI"],
                          let resolved = URL(string: uri, relativeTo: base)?.absoluteURL {
                    key = HlsKey(uri: resolved, iv: parseIv(a["IV"]))
                } else {
                    throw HlsError.unsupportedEncryption(method)
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let parts = (line.split(separator: ":").last ?? "")
                    .trimmingCharacters(in: .whitespaces)
                    .split(separator: "@")
                let length = Int(parts.first ?? "") ?? 0
                let offset = parts.count > 1 ? Int(parts[1]) ?? 0 : nextRangeOffset
                byteRange = (offset: offset, length: length)
                nextRangeOffset = offset + length
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let uri = URL(string: line, relativeTo: base)?.absoluteURL {
                    segments.append(HlsSegment(uri: uri, sequence: sequence,
                                               key: key, byteRange: byteRange))
                }
                sequence += 1
                byteRange = nil
            }
        }
        return HlsMedia(segments: segments, mapUri: mapUri)
    }

    /// AES-128-CBC decrypt one segment (PKCS7 padding, as in Dart's
    /// encrypt package default). IV = explicit playlist IV, else the
    /// media sequence number as a 128-bit big-endian integer.
    static func decryptSegment(_ data: Data, key: Data, segment: HlsSegment) throws -> Data {
        try decryptSegment(data, key: key, iv: segment.key?.iv,
                           sequence: segment.sequence)
    }

    /// Sendable-parameter form (Data/Int only) so callers can run the
    /// decrypt in a detached task off the main actor.
    static func decryptSegment(_ data: Data, key: Data, iv explicitIv: Data?,
                               sequence: Int) throws -> Data {
        let iv = explicitIv ?? sequenceIv(sequence)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, kCCKeySizeAES128,
                                ivBuf.baseAddress,
                                inBuf.baseAddress, data.count,
                                outBuf.baseAddress, outBuf.count,
                                &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw HlsError.decryptFailed }
        out.count = moved
        return out
    }

    private static func sequenceIv(_ sequence: Int) -> Data {
        var iv = Data(count: 16)
        var v = sequence
        var i = 15
        while i >= 0 && v > 0 {
            iv[i] = UInt8(v & 0xFF)
            v >>= 8
            i -= 1
        }
        return iv
    }
}
