// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A value in one of Steam's VDF files.
indirect enum VDF {
    case text(String)
    case number(UInt64)
    case section([String: VDF])

    subscript(_ path: String...) -> VDF? {
        var value: VDF? = self
        for key in path {
            guard case .section(let items)? = value else { return nil }
            value = items[key] ?? items.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
        }
        return value
    }
    var string: String? {
        switch self {
        case .text(let text): text
        case .number(let number): String(number)
        case .section: nil
        }
    }
    var int: Int? {
        switch self {
        case .text(let text): Int(text)
        case .number(let number): Int(exactly: number)
        case .section: nil
        }
    }
    var items: [String: VDF] { if case .section(let items) = self { items } else { [:] } }

    /// Steam's text form: "key" "value" and "key" { ... }.
    static func parse(_ source: String) -> VDF {
        let bytes = Array(source.utf8)
        var at = 0
        func token() -> (text: String, quoted: Bool)? {
            while at < bytes.count {
                let byte = bytes[at]
                if byte == UInt8(ascii: "/"), at + 1 < bytes.count, bytes[at + 1] == UInt8(ascii: "/") {
                    while at < bytes.count, bytes[at] != 10 { at += 1 }
                } else if byte <= 32 { at += 1 } else { break }
            }
            guard at < bytes.count else { return nil }
            if bytes[at] == UInt8(ascii: "{") || bytes[at] == UInt8(ascii: "}") {
                at += 1
                return (String(UnicodeScalar(bytes[at - 1])), false)
            }
            var out: [UInt8] = []
            if bytes[at] == UInt8(ascii: "\"") {
                at += 1
                while at < bytes.count, bytes[at] != UInt8(ascii: "\"") {
                    if bytes[at] == UInt8(ascii: "\\"), at + 1 < bytes.count {
                        at += 1
                        out.append(bytes[at] == UInt8(ascii: "n") ? 10 : bytes[at] == UInt8(ascii: "t") ? 9 : bytes[at])
                    } else { out.append(bytes[at]) }
                    at += 1
                }
                at += 1
                return (String(decoding: out, as: UTF8.self), true)
            }
            while at < bytes.count, bytes[at] > 32, bytes[at] != UInt8(ascii: "{"), bytes[at] != UInt8(ascii: "}") {
                out.append(bytes[at]); at += 1
            }
            return (String(decoding: out, as: UTF8.self), true)
        }
        func section(_ depth: Int) -> VDF {
            var items: [String: VDF] = [:]
            while let key = token() {
                if !key.quoted { if key.text == "}" { break } else { continue } }
                guard let value = token() else { break }
                if value.quoted { items[key.text] = .text(value.text) }
                else if value.text == "{" { if depth < 64 { items[key.text] = section(depth + 1) } }
                else { break }
            }
            return .section(items)
        }
        return section(0)
    }
}

/// Bounds-checked little-endian reads: these files belong to another program.
private struct Reader {
    let data: Data
    var at: Int
    let end: Int

    mutating func integer(_ size: Int) throws -> UInt64 {
        guard at >= 0, size <= end - at else { throw EmuError("Steam's app list ended early.") }
        var value: UInt64 = 0
        for i in 0..<size { value |= UInt64(data[data.startIndex + at + i]) << (8 * i) }
        at += size
        return value
    }
    mutating func text() throws -> String {
        let start = data.startIndex + at
        guard at < end, let zero = data[start..<(data.startIndex + end)].firstIndex(of: 0) else { throw EmuError("Steam's app list ended early.") }
        at = zero - data.startIndex + 1
        return String(decoding: data[start..<zero], as: UTF8.self)
    }
}

/// Steam's app list on disk, appcache/appinfo/appinfo_XX.vdf: one file per bucket.
/// A 44-byte header (magic, version, bucket, bucket count, apps, index size, string
/// count, string bytes, data bytes, 8 more), 80 bytes of index per app, the key names,
/// then per app a SHA-1 and binary VDF whose keys are numbers into the key names.
enum AppInfoFile {
    static let magic: UInt64 = 0x0756_442A

    static func parse(_ data: Data) throws -> [Int: VDF] {
        var header = Reader(data: data, at: 0, end: data.count)
        guard try header.integer(4) == magic, try header.integer(4) == 1 else { throw EmuError("Steam changed its app list's format.") }
        _ = try header.integer(8)
        let count = Int(try header.integer(4)), index = Int(try header.integer(4))
        _ = try header.integer(4)
        let nameBytes = Int(try header.integer(4)), body = Int(try header.integer(4))
        guard index == count * 80, 44 + index + nameBytes + body == data.count else { throw EmuError("Steam's app list is damaged.") }
        var names: [String] = []
        var reader = Reader(data: data, at: 44 + index, end: 44 + index + nameBytes)
        while reader.at < reader.end { names.append(try reader.text()) }
        let base = 44 + index + nameBytes
        var apps: [Int: VDF] = [:]
        for i in 0..<count {
            var entry = Reader(data: data, at: 44 + 80 * i, end: 44 + index)
            let id = Int(try entry.integer(4)), offset = Int(try entry.integer(4)), size = Int(try entry.integer(4))
            guard size >= 20, offset + size <= body else { continue }
            var reader = Reader(data: data, at: base + offset + 20, end: base + offset + size)
            let root = try section(&reader, names: names, depth: 0)
            apps[id] = root["appinfo"] ?? root
        }
        return apps
    }

    private static func section(_ reader: inout Reader, names: [String], depth: Int) throws -> VDF {
        guard depth < 64 else { throw EmuError("Steam's app list is damaged.") }
        var items: [String: VDF] = [:]
        while reader.at < reader.end {
            let kind = try reader.integer(1)
            if kind == 8 { break }
            let number = Int(try reader.integer(4))
            guard names.indices.contains(number) else { throw EmuError("Steam's app list is damaged.") }
            switch kind {
            case 0: items[names[number]] = try section(&reader, names: names, depth: depth + 1)
            case 1: items[names[number]] = .text(try reader.text())
            case 2, 3, 4, 6: items[names[number]] = .number(try reader.integer(4))
            case 7, 10: items[names[number]] = .number(try reader.integer(8))
            default: throw EmuError("Steam's app list has an unknown value.")
            }
        }
        return .section(items)
    }
}
