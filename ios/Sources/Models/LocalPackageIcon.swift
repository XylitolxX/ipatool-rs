import Compression
import Foundation
import UIKit

/// Extracts an app's icon from a locally downloaded IPA package.
///
/// Truly delisted apps have no artwork in any public catalog, so the only
/// remaining source is the package itself (the route iPadn uses for local
/// packages): read the ZIP central directory, pull the largest
/// `Payload/*.app/AppIcon*.png` (or `iTunesArtwork`) entry, undo the
/// CgBI PNG chunk Apple adds, and cache it under Documents/AppIcons.
enum LocalPackageIcon {
    static func cachedIconUrl(appId: Int64) -> String? {
        let url = iconFileUrl(appId: appId)
        return FileManager.default.fileExists(atPath: url.path) ? url.absoluteString : nil
    }

    /// Extract (or reuse the cached) icon for `appId` from the IPA at
    /// `ipaPath`. Returns a file URL string suitable for artwork fields.
    static func extractIcon(appId: Int64, ipaPath: String) -> String? {
        if let cached = cachedIconUrl(appId: appId) { return cached }
        guard let png = iconPngData(ipaPath: ipaPath),
              let image = UIImage(data: png),
              let normalized = image.pngData()
        else { return nil }
        let url = iconFileUrl(appId: appId)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard (try? normalized.write(to: url)) != nil else { return nil }
        return url.absoluteString
    }

    private static func iconFileUrl(appId: Int64) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("AppIcons", isDirectory: true)
            .appendingPathComponent("\(appId).png")
    }

    // MARK: - ZIP reading

    private struct Entry {
        let name: String
        let method: Int
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: UInt64
    }

    private static func iconPngData(ipaPath: String) -> Data? {
        let url = URL(fileURLWithPath: ipaPath)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let entries = centralDirectory(handle: handle)
        guard !entries.isEmpty else { return nil }

        // Prefer the largest AppIcon inside the .app bundle; fall back to
        // iTunesArtwork at the package root.
        let appIcons = entries.filter {
            $0.name.hasPrefix("Payload/") && $0.name.contains(".app/")
                && ($0.name as NSString).lastPathComponent.hasPrefix("AppIcon")
                && $0.name.hasSuffix(".png")
        }
        let candidates = appIcons.sorted { $0.uncompressedSize > $1.uncompressedSize }
            + entries.filter { $0.name == "iTunesArtwork" || $0.name == "iTunesArtwork@2x" }
        for entry in candidates.prefix(4) {
            if let data = entryData(handle: handle, entry: entry) {
                return normalizedPng(data)
            }
        }
        return nil
    }

    private static func centralDirectory(handle: FileHandle) -> [Entry] {
        guard let fileSize = try? handle.seekToEnd(), fileSize > 22 else { return [] }
        let tailLength = Swift.min(fileSize, 65_557)
        try? handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try? handle.read(upToCount: Int(tailLength)), tail.count >= 22 else { return [] }
        var eocd: Int? = nil
        for i in stride(from: tail.count - 22, through: 0, by: -1) {
            if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
                eocd = i
                break
            }
        }
        guard let eocd else { return [] }
        func u16(_ d: Data, _ o: Int) -> Int { Int(d[o]) | (Int(d[o + 1]) << 8) }
        func u32(_ d: Data, _ o: Int) -> UInt64 {
            UInt64(d[o]) | (UInt64(d[o + 1]) << 8) | (UInt64(d[o + 2]) << 16) | (UInt64(d[o + 3]) << 24)
        }
        let cdSize = u32(tail, eocd + 12)
        let cdOffset = u32(tail, eocd + 16)
        guard cdSize > 0, cdSize < 64 * 1024 * 1024 else { return [] }
        try? handle.seek(toOffset: cdOffset)
        guard let cd = try? handle.read(upToCount: Int(cdSize)) else { return [] }
        var entries: [Entry] = []
        var pos = 0
        while pos + 46 <= cd.count {
            guard cd[pos] == 0x50, cd[pos + 1] == 0x4B, cd[pos + 2] == 0x01, cd[pos + 3] == 0x02 else { break }
            let method = u16(cd, pos + 10)
            let compressed = u32(cd, pos + 20)
            let uncompressed = u32(cd, pos + 24)
            let nameLength = u16(cd, pos + 28)
            let extraLength = u16(cd, pos + 30)
            let commentLength = u16(cd, pos + 32)
            let localOffset = u32(cd, pos + 42)
            let nameStart = pos + 46
            guard nameStart + nameLength <= cd.count else { break }
            let name = String(data: cd.subdata(in: nameStart..<(nameStart + nameLength)), encoding: .utf8) ?? ""
            if !name.isEmpty {
                entries.append(Entry(
                    name: name, method: method,
                    compressedSize: Int(compressed), uncompressedSize: Int(uncompressed),
                    localHeaderOffset: localOffset
                ))
            }
            pos = nameStart + nameLength + extraLength + commentLength
            if entries.count >= 20_000 { break }
        }
        return entries
    }

    private static func entryData(handle: FileHandle, entry: Entry) -> Data? {
        guard entry.compressedSize > 0, entry.uncompressedSize > 0,
              entry.uncompressedSize < 16 * 1024 * 1024 else { return nil }
        try? handle.seek(toOffset: entry.localHeaderOffset)
        guard let header = try? handle.read(upToCount: 30), header.count == 30,
              header[0] == 0x50, header[1] == 0x4B, header[2] == 0x03, header[3] == 0x04
        else { return nil }
        func u16(_ d: Data, _ o: Int) -> Int { Int(d[o]) | (Int(d[o + 1]) << 8) }
        let nameLength = u16(header, 26)
        let extraLength = u16(header, 28)
        try? handle.seek(toOffset: entry.localHeaderOffset + 30 + UInt64(nameLength + extraLength))
        guard let raw = try? handle.read(upToCount: entry.compressedSize),
              raw.count == entry.compressedSize else { return nil }
        switch entry.method {
        case 0:
            return raw
        case 8:
            var output = Data(count: entry.uncompressedSize)
            let decoded = output.withUnsafeMutableBytes { dst -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return raw.withUnsafeBytes { src -> Int in
                    guard let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                    return compression_decode_buffer(
                        dstBase, entry.uncompressedSize,
                        srcBase, raw.count, nil, COMPRESSION_ZLIB
                    )
                }
            }
            guard decoded == entry.uncompressedSize else { return nil }
            return output
        default:
            return nil
        }
    }

    /// Apple-optimized (CgBI) PNGs store raw-deflate IDAT with BGRA pixels
    /// and premultiplied alpha; UIImage cannot decode them. Convert those
    /// manually; plain PNG/JPEG data passes through unchanged.
    private static func normalizedPng(_ data: Data) -> Data? {
        guard data.count > 8 else { return nil }
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard Array(data.prefix(8)) == signature else { return data }
        var isCgBI = false
        var width = 0, height = 0, bitDepth = 0, colorType = 0
        var idat = Data()
        var pos = 8
        while pos + 12 <= data.count {
            let length = (Int(data[pos]) << 24) | (Int(data[pos + 1]) << 16)
                | (Int(data[pos + 2]) << 8) | Int(data[pos + 3])
            let type = String(bytes: data[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""
            let bodyStart = pos + 8
            let chunkEnd = pos + 12 + length
            guard chunkEnd <= data.count else { return nil }
            switch type {
            case "CgBI":
                isCgBI = true
            case "IHDR" where length >= 10:
                width = (Int(data[bodyStart]) << 24) | (Int(data[bodyStart + 1]) << 16)
                    | (Int(data[bodyStart + 2]) << 8) | Int(data[bodyStart + 3])
                height = (Int(data[bodyStart + 4]) << 24) | (Int(data[bodyStart + 5]) << 16)
                    | (Int(data[bodyStart + 6]) << 8) | Int(data[bodyStart + 7])
                bitDepth = Int(data[bodyStart + 8])
                colorType = Int(data[bodyStart + 9])
            case "IDAT":
                idat.append(data[bodyStart..<(bodyStart + length)])
            default:
                break
            }
            pos = chunkEnd
            if type == "IEND" { break }
        }
        guard isCgBI else { return data }
        guard width > 0, height > 0, width <= 2048, height <= 2048,
              bitDepth == 8, colorType == 6, !idat.isEmpty else { return nil }
        let bytesPerPixel = 4
        let rowBytes = width * bytesPerPixel
        let expected = height * (rowBytes + 1)
        var inflated = Data(count: expected)
        let decoded = inflated.withUnsafeMutableBytes { dst -> Int in
            guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return idat.withUnsafeBytes { src -> Int in
                guard let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(dstBase, expected, srcBase, idat.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == expected else { return nil }
        // Undo PNG row filters, swap BGRA -> RGBA, un-premultiply alpha.
        var pixels = [UInt8](repeating: 0, count: height * rowBytes)
        let raw = [UInt8](inflated)
        for y in 0..<height {
            let filter = raw[y * (rowBytes + 1)]
            let rowStart = y * (rowBytes + 1) + 1
            for x in 0..<rowBytes {
                let value = Int(raw[rowStart + x])
                let left = x >= bytesPerPixel ? Int(pixels[y * rowBytes + x - bytesPerPixel]) : 0
                let up = y > 0 ? Int(pixels[(y - 1) * rowBytes + x]) : 0
                let upLeft = (y > 0 && x >= bytesPerPixel)
                    ? Int(pixels[(y - 1) * rowBytes + x - bytesPerPixel]) : 0
                let recon: Int
                switch filter {
                case 0: recon = value
                case 1: recon = value + left
                case 2: recon = value + up
                case 3: recon = value + (left + up) / 2
                case 4:
                    let p = left + up - upLeft
                    let pa = abs(p - left), pb = abs(p - up), pc = abs(p - upLeft)
                    let predictor = (pa <= pb && pa <= pc) ? left : (pb <= pc ? up : upLeft)
                    recon = value + predictor
                default: return nil
                }
                pixels[y * rowBytes + x] = UInt8(recon & 0xFF)
            }
        }
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let b = pixels[i], g = pixels[i + 1], r = pixels[i + 2], a = pixels[i + 3]
            if a > 0, a < 255 {
                let alpha = Int(a)
                pixels[i] = UInt8(Swift.min(255, Int(r) * 255 / alpha))
                pixels[i + 1] = UInt8(Swift.min(255, Int(g) * 255 / alpha))
                pixels[i + 2] = UInt8(Swift.min(255, Int(b) * 255 / alpha))
            } else {
                pixels[i] = r
                pixels[i + 1] = g
                pixels[i + 2] = b
            }
            pixels[i + 3] = a
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: rowBytes, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              )
        else { return nil }
        return UIImage(cgImage: cgImage).pngData()
    }
}
