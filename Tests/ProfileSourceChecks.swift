import Foundation

func checkProfileSource() throws -> Int {
    var count = 0
    func expect(_ result: Bool, _ reason: String, line: Int = #line) throws {
        guard result else { throw Validation.message("ProfileSourceChecks.swift \(line) \(reason)") }
        count += 1
    }

    let input = #"""
    // 🏠 订阅示例
    {
      "介绍": "🦊 \", /* 保留 */ // 保留",
      /* "inbounds": "注释里的伪字段" */
      "outbounds": [
        { "tag": "東京✈️", "bind_\u0069nterface" /* 💻 */ : "en0" , },
        { "tag": "上海", "url": "https://example.test/a//b?q=/*x*/", },
      ],
      "route" : {"rules":[[{"n": -0.12300E+05, "ok":true, "empty":null}]],},
      "inbounds": [{"type":"tun"}], // 忽略
    }
    """#
    let source = try ProfileSource(input)
    let raw = input as NSString
    let paths = source.fields.map(\.path)
    let ranges = source.fields.map(\.range)
    try expect(source.json.utf16.count == raw.length, "清理后偏移量变化")
    try expect(!source.json.contains("伪字段") && !source.json.contains("忽略"), "注释仍在文档中")
    try expect(source.json.contains("-0.12300E+05"), "数值精度或写法变化")
    try expect(source.json.contains(#""🦊 \", /* 保留 */ // 保留""#), "字符串被误作注释")
    try expect(source.json.contains(#""bind_\u0069nterface""#), "原始键名被改写")
    try expect(ranges.map(\.location) == ranges.map(\.location).sorted(), "字段未按原文顺序排列")
    try expect(paths.filter { $0 == ["inbounds"] }.count == 1, "注释中的字段被标记")
    try expect(paths.contains(["outbounds","1","tag"]), "不同对象的同名键应独立")
    func checkSlice(_ path: [String], _ expected: String) throws {
        guard let field = source.fields.first(where: { $0.path == path }) else {
            throw Validation.message("没有找到预期字段。")
        }
        try expect(raw.substring(with: field.range) == expected, "字段选择范围错误")
    }
    try checkSlice(["outbounds","0","bind_interface"], #""bind_\u0069nterface" /* 💻 */ : "en0""#)
    try checkSlice(["outbounds","1","url"], #""url": "https://example.test/a//b?q=/*x*/""#)
    try checkSlice(["route"], #""route" : {"rules":[[{"n": -0.12300E+05, "ok":true, "empty":null}]],}"#)
    try checkSlice(["route","rules","0","0","n"], #""n": -0.12300E+05"#)
    try checkSlice(["inbounds"], #""inbounds": [{"type":"tun"}]"#)
    let doc = try JSONSerialization.jsonObject(with: Data(source.json.utf8)) as? [String: Any]
    let rows = doc?["outbounds"] as? [[String: String]]
    try expect(rows?.first?["bind_interface"] == "en0", "标准解析器无法读取清理后的配置")
    try expect(rows?.last?["url"] == "https://example.test/a//b?q=/*x*/", "URL 内容变化")

    let escapes = #"{"a\/b\"c\\d\b\f\n\r\t\uD83D\uDE80": "text\\", "x":0, "y":false}"#
    let escaped = try ProfileSource(escapes)
    try expect(escaped.json == escapes, "标准 JSON 不应被重新编码")
    try expect(escaped.fields.first?.path == ["a/b\"c\\d\u{8}\u{c}\n\r\t🚀"], "键名转义解码错误")
    let spaced = "\u{feff}\n\t{\u{3000}\"项\": [ // 🌙\r\n1,2,\u{00a0}3, /* 🌸 */ ],\u{2028}}"
    let compact = try ProfileSource(spaced)
    let spacedDoc = try JSONSerialization.jsonObject(with: Data(compact.json.utf8)) as? [String: [Int]]
    try expect(spacedDoc?["项"] == [1,2,3], "空白字符、行末注释或尾逗号处理错误")
    let indices = try ProfileSource("[" + String(repeating: "false,", count: 12) + #"{"":true}]"#)
    try expect(indices.fields.first?.path == ["12",""], "数组下标或空键名定位错误")
    let exact = #"{"id":18446744073709551615,"scale":1e-105,"text":"https:\/\/example.test"}"#
    try expect(try ProfileSource(exact).json == exact, "不应通过浮点数重写源值")

    func reject(_ malformed: String, contains expected: String? = nil, line: Int = #line) throws {
        do {
            _ = try ProfileSource(malformed)
        } catch let Validation.message(reason) {
            try expect(!reason.contains("PrivateMarker"), "错误提示泄露了字段或内容", line: line)
            if let expected { try expect(reason.contains(expected), "错误定位不准确", line: line) }
            return
        }
        throw Validation.message("ProfileSourceChecks.swift \(line) 接受了无效输入")
    }
    try reject("{\r\n  \"🦊\":0,\r\n  \"\\ud83e\\udd8a\":1}", contains: "第 3 行第 3 列")
    try reject(#"{"PrivateMarker":"secret","\u0050rivateMarker":false}"#, contains: "重复")
    try reject(#"{"x":[{"a":1,"a":2}]}"#, contains: "重复")
    try reject("/* one\r\ntwo */\r\n{\t\"x\": }", contains: "第 3 行第 8 列")
    try reject("/*\u{2028}*/ // end\u{85}{\"🦊\": 1, ?}", contains: "第 3 行第 11 列")
    try reject(#"{"password":"PrivateMarker\k"}"#, contains: "转义")
    try reject(#"{"tag":"PrivateMarker"#, contains: "未结束")
    for illegal in [
        "", "// end", "/*", "/*/", "/x", "/* ok */ /* end", "{} {}", "[]null", "{\"raw\":\"\n\"}",
        "[,]", "[0,,]", "[1 2]", "[1/*x*/2]", "[0,/*x*/", "{,}", "{x:2}", #"{"a" 0}"#, #"{"a":}"#,
        #"{"bad":true,,}"#, #"{"a":0]"#, #""\uD800""#, #""\uDC00""#, #""\uD800\u0030""#, #""\u12G0""#,
        #""\u12"#, #""\uD800\"""#, "true\u{0}", "tru", "nill", "fals", "NaN", "+1", "-", ".1", "01", "-01",
        "0.", "1e", "1e+", "1E-+1", "0x20", "0.0.0", "false // end\n PrivateMarker"
    ] {
        try reject(illegal)
    }
    func nested(_ depth: Int) -> String {
        String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)
    }
    try expect(try ProfileSource(nested(64)).fields.isEmpty, "边界深度应可读取")
    try reject(nested(65), contains: "64")
    let limit = "\"" + String(repeating: "🦊", count: 524_287) + "xx\""
    try expect(try ProfileSource(limit).json == limit, "恰好 2 MiB 的输入应可读取")
    try reject(String(repeating: "🦊", count: 524_289), contains: "2 MB")
    return count
}
