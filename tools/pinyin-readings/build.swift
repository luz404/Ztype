// 生成多音字词表 Resources/Pinyin/phrase_readings.txt（src/QTPinyinReading.m 用）。
// 用法：
//   bash tools/pinyin-readings/fetch.sh <空目录>
//   xcrun swiftc -O tools/pinyin-readings/build.swift -o /tmp/build-readings
//   /tmp/build-readings <目录>/large_pinyin.txt <目录>/pinyin.txt Resources/Pinyin/phrase_readings.txt
// 数据：mozillazg/phrase-pinyin-data（MIT，许可证 engine/licenses/phrase-pinyin-data-LICENSE），
//   提交和 SHA-256 固定在 fetch.sh 里：large_pinyin.txt（约 41 万词）、pinyin.txt（约 4.7 万常用词）。
// 收哪些词：
//   1. 例外词：大表读音（不看声调）和系统 CFStringTransform 逐字注音不一样的词（银行、重庆、音乐……）。
//   2. 挡板词：常用词表里含「易注错的字」、但系统已经注对的词（长大、长度……）。
//      最长匹配时它们先占住位置，挡住跨词边界的误匹配；读音也写死在表里，不随系统转写版本变。
//   易注错的字 = 在某个例外词里被系统注错的那一位上的字。
// 同一个词有多行时取第一行（上游的手工纠正排在前面）。
// 格式：一行「词<Tab>拼音」，拼音小写、空格分隔、ü 写 v、声调写成数字（yin2 hang2，轻声不写）；
// 按词排序；# 开头是注释。注音规则必须和 src/QTPinyinReading.m 的 QTReadingNumbered 一样。
import Foundation

// 带声调的拉丁拼音 → 数字声调（lüè → lve4）。不是一个合法音节返回 nil。
func numbered(_ raw: String) -> String? {
    var out = "", tone = 0
    let text = raw.trimmingCharacters(in: .whitespaces).lowercased().decomposedStringWithCanonicalMapping
    for u in text.unicodeScalars {
        switch u.value {
        case 0x61...0x7A: out.unicodeScalars.append(u)
        case 0x308:
            guard out.hasSuffix("u") else { return nil }
            out.removeLast(); out += "v"
        case 0x304: tone = 1
        case 0x301: tone = 2
        case 0x30C: tone = 3
        case 0x300: tone = 4
        default: return nil
        }
    }
    guard !out.isEmpty, out.count <= 6 else { return nil }
    return tone > 0 ? out + String(tone) : out
}
func plain(_ s: String) -> String { String(s.filter { ("a"..."z").contains($0) }) }

var charCache: [Character: String] = [:]
func cfChar(_ c: Character) -> String {
    if let hit = charCache[c] { return hit }
    let m = NSMutableString(string: String(c))
    CFStringTransform(m, nil, kCFStringTransformMandarinLatin, false)
    let r = numbered(m as String).map(plain) ?? ""
    charCache[c] = r
    return r
}
func isHan(_ c: Character) -> Bool {
    guard c.unicodeScalars.count == 1, let u = c.unicodeScalars.first?.value else { return false }
    return (0x4E00...0x9FFF).contains(u) || (0x3400...0x4DBF).contains(u)
}
func load(_ path: String) -> [(String, [String])] {
    var seen = Set<String>(), out: [(String, [String])] = []
    for line in try! String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
        if line.hasPrefix("#") { continue }
        let parts = line.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { continue }
        let word = parts[0].trimmingCharacters(in: .whitespaces)
        let body = parts[1].split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let syllables = body.split(separator: " ").compactMap { numbered(String($0)) }
        guard word.count >= 2, word.count <= 16, word.allSatisfy(isHan), syllables.count == word.count,
              body.split(separator: " ").count == word.count, !seen.contains(word) else { continue }
        seen.insert(word)
        out.append((word, syllables))
    }
    return out
}

let args = CommandLine.arguments
guard args.count == 4 else {
    print("usage: build-readings <large_pinyin.txt> <pinyin.txt> <out>")
    exit(2)
}
let large = load(args[1]), common = load(args[2])
var table: [String: [String]] = [:]
var risky = Set<Character>()
for (word, syllables) in large {
    var wrong = false
    for (c, s) in zip(word, syllables) where cfChar(c) != plain(s) { risky.insert(c); wrong = true }
    if wrong { table[word] = syllables }
}
let exceptionCount = table.count
var blockerCount = 0
for (word, syllables) in common where table[word] == nil && word.contains(where: risky.contains) {
    table[word] = syllables
    blockerCount += 1
}
var lines = ["# Ztype 多音字词表：由 tools/pinyin-readings/build.swift 生成，不要手改。数据：mozillazg/phrase-pinyin-data（MIT）"]
for word in table.keys.sorted() { lines.append("\(word)\t\(table[word]!.joined(separator: " "))") }
let output = lines.joined(separator: "\n") + "\n"
try! output.write(toFile: args[3], atomically: true, encoding: .utf8)
print("例外词 \(exceptionCount)，挡板词 \(blockerCount)，易注错的字 \(risky.count)，合计 \(table.count) 词，\(output.utf8.count / 1024) KB")
