// 生成语音输入用的名句 / 成语库 Resources/Voice/voice_phrases.txt。
// 用法（和输入法同一套注音，所以要链接 src/QTPinyinReading.m）：
//   xcrun clang -fobjc-arc -O2 -c src/QTPinyinReading.m -o /tmp/QTPinyinReading.o
//   xcrun swiftc -O -import-objc-header src/QTPinyinReading.h tools/voice-phrases/build.swift /tmp/QTPinyinReading.o -o /tmp/build-phrases
//   /tmp/build-phrases <古诗文 json 目录> <idiom.json> <pinyin_simp.dict.yaml> <Resources/Pinyin/phrase_readings.txt> <输出>
// 数据来源（都是 MIT，许可证在 engine/licenses/）：
//   chinese-poetry/chinese-poetry：古文观止、唐诗三百首、宋词三百首、千家诗、诗经、楚辞、论语、孟子、大学、中庸、
//     三字经、弟子规、幼学琼林、声律启蒙、朱子家训、增广贤文、曹操诗集、纳兰性德诗集
//   pwxcoo/chinese-xinhua：data/idiom.json（成语）
// 文件格式（一行一条，Tab 分隔，拼音不带声调、ü 写 v，用 src/QTPinyinReading 注音（#56 多音字按词查表，查不到退回系统转写），和识别结果的注音方式一致）：
//   I  成语  拼音
//   K  四字词（读音和某个成语几乎一样、本身是正经词，不许被改成成语）
//   P  小句1|小句2|…  拼音1|拼音2|…     （一段原文按标点切开，只留汉字）
import Foundation

func isHan(_ c: Character) -> Bool {
    guard c.unicodeScalars.count == 1, let u = c.unicodeScalars.first?.value else { return false }
    return (0x4E00...0x9FFF).contains(u) || (0x3400...0x4DBF).contains(u)
}
func pinyin(_ text: String) -> [String]? {
    guard let parts = QTPinyinReadingSyllables(text), parts.count == text.count,
          parts.allSatisfy({ $0.allSatisfy { ("a"..."z").contains($0) } }) else { return nil }
    return parts
}

let args = CommandLine.arguments
guard args.count == 6 else { print("usage: build <poetry-dir> <idiom.json> <pinyin_simp.dict.yaml> <phrase_readings.txt> <out>"); exit(2) }
QTPinyinReadingSetTablePath(args[4])
var lines: [String] = ["# Ztype 语音名句库：由 tools/voice-phrases/build.swift 生成，不要手改。数据：chinese-poetry、chinese-xinhua、phrase-pinyin-data（MIT）"]

// 1. 古诗文
var texts: [String] = []
func walk(_ x: Any) {
    if let s = x as? String { texts.append(s) }
    else if let a = x as? [Any] { a.forEach(walk) }
    else if let d = x as? [String: Any] {
        for (k, v) in d where ["paragraphs", "content", "para", "contents", "text"].contains(k) || v is [Any] || v is [String: Any] { walk(v) }
    }
}
let files = try! FileManager.default.contentsOfDirectory(atPath: args[1]).filter { $0.hasSuffix(".json") }.sorted()
for f in files { walk(try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1] + "/" + f)))) }
var seenParagraphs = Set<String>(), clauseCount = 0
for raw in texts {
    let para = raw.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? raw
    var clauses: [String] = [], cur = ""
    for c in para { if isHan(c) { cur.append(c) } else if !cur.isEmpty { clauses.append(cur); cur = "" } }
    if !cur.isEmpty { clauses.append(cur) }
    // 注不出音的小句当断点：前后分成两段。
    var chain: [(String, [String])] = []
    func emit() {
        defer { chain = [] }
        guard chain.reduce(0, { $0 + $1.0.count }) >= 6 else { return }
        let text = chain.map { $0.0 }.joined(separator: "|")
        guard !seenParagraphs.contains(text) else { return }
        seenParagraphs.insert(text); clauseCount += chain.count
        lines.append("P\t\(text)\t\(chain.map { $0.1.joined(separator: " ") }.joined(separator: "|"))")
    }
    for c in clauses { if let p = pinyin(c) { chain.append((c, p)) } else { emit() } }
    emit()
}

// 2. 成语
var idioms: [String: [String]] = [:]
for e in try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[2]))) as! [[String: Any]] {
    guard let w = e["word"] as? String, w.count == 4, w.allSatisfy(isHan), idioms[w] == nil, let p = pinyin(w) else { continue }
    idioms[w] = p
}
for w in idioms.keys.sorted() { lines.append("I\t\(w)\t\(idioms[w]!.joined(separator: " "))") }

// 3. 和成语读音几乎一样的正经四字词（例：成语「无庸置疑」旁边的「毋庸置疑」、「香港特区」旁边的「香港地区」）
var near = Set<String>()   // 成语读音，以及把其中一个音节换成 * 的写法
for (_, p) in idioms {
    near.insert(p.joined(separator: " "))
    for i in 0..<4 { var q = p; q[i] = "*"; near.insert(q.joined(separator: " ")) }
}
var protected = Set<String>()
for line in try! String(contentsOfFile: args[3], encoding: .utf8).split(separator: "\n") {
    guard let w = line.split(separator: "\t").first.map(String.init), w.count == 4, w.allSatisfy(isHan), idioms[w] == nil,
          let p = pinyin(w) else { continue }
    // 只收「同音或只差一个音节」的：其余的本来就不会被改
    var hit = near.contains(p.joined(separator: " "))
    for i in 0..<4 where !hit { var q = p; q[i] = "*"; hit = near.contains(q.joined(separator: " ")) }
    if hit { protected.insert(w) }
}
for w in protected.sorted() { lines.append("K\t\(w)") }

try! (lines.joined(separator: "\n") + "\n").write(toFile: args[5], atomically: true, encoding: .utf8)
print("段落 \(seenParagraphs.count)（小句 \(clauseCount)），成语 \(idioms.count)，保护词 \(protected.count)")
