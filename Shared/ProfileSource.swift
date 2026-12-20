import Foundation

/// Ranges refer to the editor's original UTF-16 text. Replacing JSONC trivia
/// with spaces also keeps the cleaned document at the same offsets.
struct ProfileSource {
    struct Field {
        let path: [String]
        let range: NSRange
        let valueStart: Int
        var comma: Int?
    }

    let json: String
    let fields: [Field]

    init(_ source: String) throws {
        guard source.utf8.count <= 2_097_152 else {
            throw Validation.message("配置不能超过 2 MB。")
        }
        var scanner = Scanner(text: Array(source.utf16))
        try scanner.scan()
        json = scanner.changed ? String(decoding: scanner.text, as: UTF16.self) : source
        fields = scanner.fields
    }

    private struct Scanner {
        var text: [UInt16]
        var index = 0
        var changed = false
        var fields: [Field] = []

        // Only grammar tokens use this view. Inside strings, retain the
        // original UTF-16 units, including both halves of supplementary scalars.
        var token: Unicode.Scalar? {
            index < text.count ? Unicode.Scalar(text[index]) : nil
        }

        func error(_ reason: String, at position: Int? = nil) -> Validation {
            var line = 1, column = 1
            let end = position ?? index
            for i in 0..<end {
                switch text[i] {
                case 13: line += 1; column = 1
                case 10:
                    if i == 0 || text[i - 1] != 13 { line += 1 }
                    column = 1
                default: column += 1
                }
            }
            return .message("配置第 \(line) 行第 \(column) 列，\(reason)。")
        }

        mutating func scan() throws {
            if token == "\u{feff}" { blank(index); index += 1 }
            try skipTrivia()
            try value(path: [])
            try skipTrivia()
            guard index == text.count else { throw error("配置末尾有多余内容") }
        }

        mutating func blank(_ i: Int) {
            switch text[i] {
            case 10, 13: return
            case 0x85, 0x2028, 0x2029: text[i] = 10
            default: text[i] = 32
            }
            changed = true
        }

        mutating func skipTrivia() throws {
            while let c = token {
                switch c {
                case " ", "\t", "\n", "\r": index += 1
                case "/":
                    let start = index
                    index += 1
                    if token == "/" {
                        index += 1
                        while index < text.count, token != "\n", token != "\r", token != "\u{85}",
                              token != "\u{2028}", token != "\u{2029}" { index += 1 }
                    } else if token == "*" {
                        index += 1
                        while index + 1 < text.count, !(token == "*" && text[index + 1] == 47) { index += 1 }
                        guard index + 1 < text.count else { throw error("块注释未结束", at: start) }
                        index += 2
                    } else { throw error("注释格式不正确", at: start) }
                    for i in start..<index { blank(i) }
                default:
                    guard c.properties.isWhitespace else { return }
                    blank(index)
                    index += 1
                }
            }
        }

        mutating func value(path: [String], element: Int? = nil) throws {
            guard path.count + (element == nil ? 0 : 1) <= 64 else { throw error("嵌套超过 64 层") }
            guard let token else { throw error("缺少有效的 JSON 值") }
            switch token {
            case "{", "[":
                // Long lists of addresses have no descendant keys. Avoid
                // allocating a path for each scalar element.
                let nested = element.map { path + [String($0)] } ?? path
                try container(path: nested, object: token == "{")
            case "\"": try string()
            case "n": try literal("null")
            case "f": try literal("false")
            case "t": try literal("true")
            case "-", "0"..."9": try number()
            default: throw error("缺少有效的 JSON 值")
            }
        }

        mutating func container(path: [String], object: Bool) throws {
            let close: Unicode.Scalar = object ? "}" : "]"
            index += 1
            try skipTrivia()
            var keys = Set<String>()
            var count = 0
            var previousField: Int?
            while token != close {
                if count > 0 {
                    guard token == "," else { throw error("缺少逗号或结束括号") }
                    let comma = index
                    if let previousField { fields[previousField].comma = comma }
                    index += 1
                    try skipTrivia()
                    if token == close { blank(comma); break }
                }
                if object {
                    let start = index
                    guard token == "\"" else { throw error("字段名需要双引号") }
                    let name = try string(decode: true)
                    guard keys.insert(name).inserted else { throw error("字段名重复", at: start) }
                    try skipTrivia()
                    guard token == ":" else { throw error("字段名后缺少冒号") }
                    index += 1
                    try skipTrivia()
                    let keyPath = path + [name]
                    // Reserve the parent before its descendants so fields stay
                    // in source order even when a value is an entire object.
                    let slot = fields.count
                    let valueStart = index
                    previousField = slot
                    fields.append(Field(path: keyPath, range: NSRange(), valueStart: valueStart))
                    try value(path: keyPath)
                    fields[slot] = Field(path: keyPath, range: NSRange(location: start, length: index - start),
                                         valueStart: valueStart)
                } else {
                    try value(path: path, element: count)
                }
                count += 1
                try skipTrivia()
            }
            index += 1
        }

        @discardableResult
        mutating func string(decode: Bool = false) throws -> String {
            let start = index
            index += 1
            var segment = index
            var decoded: [UInt16] = []
            while index < text.count {
                if text[index] == 34 { // closing quote
                    let end = index
                    index += 1
                    guard decode else { return "" }
                    if decoded.isEmpty { return String(decoding: text[segment..<end], as: UTF16.self) }
                    decoded.append(contentsOf: text[segment..<end])
                    return String(decoding: decoded, as: UTF16.self)
                }
                guard text[index] >= 32 else { throw error("字符串中的控制字符需要转义") }
                guard text[index] == 92 else { index += 1; continue } // backslash
                if decode { decoded.append(contentsOf: text[segment..<index]) }
                index += 1
                let unit: UInt16
                switch token {
                case "\"", "/", "\\": unit = text[index]; index += 1
                case "b": unit = 8; index += 1
                case "f": unit = 12; index += 1
                case "n": unit = 10; index += 1
                case "r": unit = 13; index += 1
                case "t": unit = 9; index += 1
                case "u":
                    let high = try hexEscape()
                    if (0xd800...0xdbff).contains(high) {
                        guard token == "\\" else { throw error("Unicode 转义不完整") }
                        index += 1
                        guard token == "u" else { throw error("Unicode 转义不完整") }
                        unit = try hexEscape()
                        guard (0xdc00...0xdfff).contains(unit) else { throw error("Unicode 转义不正确") }
                        if decode { decoded.append(high) }
                    } else {
                        guard !(0xdc00...0xdfff).contains(high) else { throw error("Unicode 转义不正确") }
                        unit = high
                    }
                default: throw error("字符串转义不正确")
                }
                if decode { decoded.append(unit) }
                segment = index
            }
            throw error("字符串未结束", at: start)
        }

        mutating func hexEscape() throws -> UInt16 {
            index += 1 // u
            var value: UInt16 = 0
            for _ in 0..<4 {
                guard index < text.count else { throw error("Unicode 转义不完整") }
                let c = text[index]
                value <<= 4
                switch c {
                case 48...57: value += c - 48
                case 65...70: value += c - 55
                case 97...102: value += c - 87
                default: throw error("Unicode 转义需要四位十六进制数")
                }
                index += 1
            }
            return value
        }

        mutating func literal(_ word: String) throws {
            for c in word.utf16 {
                guard index < text.count, text[index] == c else { throw error("JSON 值拼写不正确") }
                index += 1
            }
        }

        mutating func digits() throws {
            let start = index
            while index < text.count, (48...57).contains(text[index]) { index += 1 }
            guard index > start else { throw error("缺少数字") }
        }

        mutating func number() throws {
            if token == "-" { index += 1 }
            if token == "0" { index += 1 } else { try digits() }
            if token == "." { index += 1; try digits() }
            if token == "e" || token == "E" {
                index += 1
                if token == "+" || token == "-" { index += 1 }
                try digits()
            }
        }
    }
}
