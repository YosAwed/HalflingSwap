// HalflingSwap - Human68k boot XDF -> Halfling68k boot XDF converter
//
// Drag & drop a standard X68000 2HD XDF image that contains HUMAN.SYS
// and COMMAND.X; a new image is written next to it as
// "<name>_halfling.xdf" in which the OS is replaced by Halfling68k
// (https://github.com/yunkya2/halfling68k, MIT license):
//
//   * sector 0 becomes Halfling's boot sector (boot.bin resource)
//   * HUMAN.SYS and COMMAND.X are removed
//   * HALFLING.SYS (halfling.bin resource) is added as the first data
//     file, allocated contiguously (the Halfling boot sector loads it
//     that way)
//   * every other file/directory is carried over byte-for-byte,
//     keeping names (incl. Human68k 18.3 long-name fields), attributes
//     and timestamps
//
// The image is rebuilt with the same FAT12 layout that Halfling's own
// mkxdf.py produces (1 reserved sector, 2 FATs of 2 sectors, 192 root
// entries, 1024-byte sectors). Data stored outside files (copy
// protection, raw sector tricks) is NOT preserved.
//
// Build with build.command (swiftc, no Xcode project needed).

import AppKit

// MARK: - FAT12 constants (standard X68000 2HD, same as mkxdf.py)

let SECTOR = 1024
let TOTAL = 1232            // 77 cyl * 2 head * 8 sec
let NFATS = 2
let SPF = 2                 // sectors per FAT
let ROOT_ENTRIES = 192
let ROOT_SECTORS = ROOT_ENTRIES * 32 / SECTOR   // 6
let DATA_START = 1 + NFATS * SPF + ROOT_SECTORS // sector 9

let DROP_NAMES: [[UInt8]] = [
    Array("HUMAN   SYS".utf8),
    Array("COMMAND X  ".utf8),
]
let SHELL_NAME: [UInt8] = Array("HALFLINGSYS".utf8)

enum SwapError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self { case .message(let s): return s }
    }
}

func u16le(_ b: [UInt8], _ off: Int) -> Int { Int(b[off]) | Int(b[off + 1]) << 8 }
func u32le(_ b: [UInt8], _ off: Int) -> Int {
    Int(b[off]) | Int(b[off + 1]) << 8 | Int(b[off + 2]) << 16 | Int(b[off + 3]) << 24
}

// MARK: - Source image reader

final class SourceImage {
    let d: [UInt8]
    let fatOff: Int
    let rootOff: Int

    init(_ data: [UInt8]) throws {
        guard data.count == TOTAL * SECTOR else {
            throw SwapError.message("2HDのXDFイメージではありません（\(data.count) バイト）")
        }
        let bps = u16le(data, 11), spc = Int(data[13]), res = u16le(data, 14)
        let nfat = Int(data[16]), nroot = u16le(data, 17)
        let tot = u16le(data, 19), spf = u16le(data, 22)
        guard bps == SECTOR && spc == 1 && res == 1 && nfat == NFATS
                && nroot == ROOT_ENTRIES && tot == TOTAL && spf == SPF else {
            throw SwapError.message(
                "未対応のジオメトリです: bps=\(bps) spc=\(spc) res=\(res) fats=\(nfat) root=\(nroot) total=\(tot) spf=\(spf)（標準2HDのみ対応）")
        }
        d = data
        fatOff = res * SECTOR
        rootOff = (res + nfat * spf) * SECTOR
    }

    func fatGet(_ n: Int) -> Int {
        let o = fatOff + n * 3 / 2
        let v = Int(d[o]) | Int(d[o + 1]) << 8
        return (n & 1) != 0 ? (v >> 4) : (v & 0xFFF)
    }

    func chain(_ c0: Int) -> [Int] {
        var out: [Int] = []
        var c = c0
        while c >= 2 && c < 0xFF8 {
            out.append(c)
            c = fatGet(c)
        }
        return out
    }

    func readChain(_ clus: Int, _ size: Int) -> [UInt8] {
        var out: [UInt8] = []
        for c in chain(clus) {
            let s = DATA_START + c - 2
            out += d[(s * SECTOR)..<((s + 1) * SECTOR)]
        }
        return Array(out.prefix(size))
    }

    func parseDir(_ raw: [UInt8]) -> [[UInt8]] {
        var entries: [[UInt8]] = []
        var i = 0
        while i + 32 <= raw.count {
            let e = Array(raw[i..<(i + 32)])
            if e[0] == 0x00 { break }
            if e[0] != 0xE5 { entries.append(e) }
            i += 32
        }
        return entries
    }

    func rootEntries() -> [[UInt8]] {
        parseDir(Array(d[rootOff..<(rootOff + ROOT_SECTORS * SECTOR)]))
    }

    func dirEntries(_ clus: Int) -> [[UInt8]] {
        var raw: [UInt8] = []
        for c in chain(clus) {
            let s = DATA_START + c - 2
            raw += d[(s * SECTOR)..<((s + 1) * SECTOR)]
        }
        return parseDir(raw)
    }
}

// MARK: - File tree

final class Node {
    var name11: [UInt8]
    var longname: [UInt8]   // Human68k 18.3 extension (entry bytes 12..<22)
    var attr: UInt8
    var stamp: [UInt8]      // entry bytes 14..<26 (12 bytes)
    var data: [UInt8]?
    var children: [Node]?

    init(entry e: [UInt8]) {
        name11 = Array(e[0..<11])
        attr = e[11]
        longname = Array(e[12..<22])
        stamp = Array(e[14..<26])
    }
}

func extractTree(_ img: SourceImage) -> (label: [UInt8]?, nodes: [Node]) {
    var label: [UInt8]? = nil
    var nodes: [Node] = []
    for e in img.rootEntries() {
        if (e[11] & 0x08) != 0 {
            if label == nil { label = e }
            continue
        }
        let node = Node(entry: e)
        let clus = u16le(e, 26), size = u32le(e, 28)
        if (e[11] & 0x10) != 0 {
            node.children = extractDir(img, clus)
        } else {
            node.data = size > 0 ? img.readChain(clus, size) : []
        }
        nodes.append(node)
    }
    return (label, nodes)
}

func extractDir(_ img: SourceImage, _ clus: Int) -> [Node] {
    let dot: [UInt8] = Array(".          ".utf8)
    let dotdot: [UInt8] = Array("..         ".utf8)
    var nodes: [Node] = []
    for e in img.dirEntries(clus) {
        let name = Array(e[0..<11])
        if name == dot || name == dotdot { continue }
        let node = Node(entry: e)
        let c = u16le(e, 26), size = u32le(e, 28)
        if (e[11] & 0x10) != 0 {
            node.children = extractDir(img, c)
        } else {
            node.data = size > 0 ? img.readChain(c, size) : []
        }
        nodes.append(node)
    }
    return nodes
}

// MARK: - Image builder (mkxdf.py layout)

final class Builder {
    var img: [UInt8]
    var fat: [Int]
    var nextCluster = 2
    var root: [[UInt8]] = []
    let nclusters = TOTAL - DATA_START

    init(boot: [UInt8]) {
        img = [UInt8](repeating: 0, count: TOTAL * SECTOR)
        img.replaceSubrange(0..<SECTOR, with: boot)
        fat = [Int](repeating: 0, count: nclusters + 2)
        fat[0] = 0xFFE
        fat[1] = 0xFFF
    }

    func allocChain(_ data: [UInt8]) throws -> Int {
        let n = max(1, (data.count + SECTOR - 1) / SECTOR)
        guard nextCluster + n - 2 <= nclusters else {
            throw SwapError.message("ファイルがXDFイメージに収まりません")
        }
        let first = nextCluster
        for i in 0..<n {
            let cl = nextCluster
            nextCluster += 1
            fat[cl] = (i < n - 1) ? cl + 1 : 0xFFF
            let lba = DATA_START + cl - 2
            let chunk = data[(i * SECTOR)..<min((i + 1) * SECTOR, data.count)]
            img.replaceSubrange((lba * SECTOR)..<(lba * SECTOR + chunk.count),
                                with: chunk)
        }
        return first
    }

    static func entry(name11: [UInt8], longname: [UInt8], attr: UInt8,
                      stamp: [UInt8], cluster: Int, size: Int) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 32)
        e.replaceSubrange(0..<11, with: name11.prefix(11))
        e[11] = attr
        var ln = longname.prefix(10)
        while ln.count < 10 { ln.append(0) }
        e.replaceSubrange(12..<22, with: ln)
        var st = stamp.prefix(12)
        while st.count < 12 { st.append(0) }
        e.replaceSubrange(14..<26, with: st)
        e[26] = UInt8(cluster & 0xFF)
        e[27] = UInt8((cluster >> 8) & 0xFF)
        e[28] = UInt8(size & 0xFF)
        e[29] = UInt8((size >> 8) & 0xFF)
        e[30] = UInt8((size >> 16) & 0xFF)
        e[31] = UInt8((size >> 24) & 0xFF)
        return e
    }

    func addNode(_ entries: inout [[UInt8]], _ node: Node,
                 _ parentCluster: Int) throws {
        if let children = node.children {
            let cl = nextCluster
            nextCluster += 1
            fat[cl] = 0xFFF
            entries.append(Builder.entry(name11: node.name11,
                                         longname: node.longname,
                                         attr: node.attr, stamp: node.stamp,
                                         cluster: cl, size: 0))
            var sub: [[UInt8]] = [
                Builder.entry(name11: Array(".          ".utf8),
                              longname: [], attr: 0x10, stamp: node.stamp,
                              cluster: cl, size: 0),
                Builder.entry(name11: Array("..         ".utf8),
                              longname: [], attr: 0x10, stamp: node.stamp,
                              cluster: parentCluster, size: 0),
            ]
            for child in children {
                try addNode(&sub, child, cl)
            }
            try finishDir(cl, sub)
        } else {
            let data = node.data ?? []
            let cl = data.isEmpty ? 0 : try allocChain(data)
            entries.append(Builder.entry(name11: node.name11,
                                         longname: node.longname,
                                         attr: node.attr, stamp: node.stamp,
                                         cluster: cl, size: data.count))
        }
    }

    func finishDir(_ cluster: Int, _ entries: [[UInt8]]) throws {
        let data = entries.flatMap { $0 }
        let need = max(1, (data.count + SECTOR - 1) / SECTOR)
        var cl = cluster
        for i in 0..<need {
            if i > 0 {
                let nxt = try allocChain([])
                fat[cl] = nxt
                cl = nxt
            }
            let lba = DATA_START + cl - 2
            let chunk = data[(i * SECTOR)..<min((i + 1) * SECTOR, data.count)]
            img.replaceSubrange((lba * SECTOR)..<(lba * SECTOR + chunk.count),
                                with: chunk)
        }
    }

    func finish() -> [UInt8] {
        var fatBytes = [UInt8](repeating: 0, count: SPF * SECTOR)
        for (i, v) in fat.enumerated() {
            let off = i * 3 / 2
            if i % 2 == 0 {
                fatBytes[off] = UInt8(v & 0xFF)
                fatBytes[off + 1] = (fatBytes[off + 1] & 0xF0) | UInt8((v >> 8) & 0x0F)
            } else {
                fatBytes[off] = (fatBytes[off] & 0x0F) | UInt8((v << 4) & 0xF0)
                fatBytes[off + 1] = UInt8((v >> 4) & 0xFF)
            }
        }
        for i in 0..<NFATS {
            let lba = 1 + i * SPF
            img.replaceSubrange((lba * SECTOR)..<((lba + SPF) * SECTOR),
                                with: fatBytes)
        }
        var rootBytes = root.flatMap { $0 }
        rootBytes += [UInt8](repeating: 0,
                             count: ROOT_SECTORS * SECTOR - rootBytes.count)
        let lba = 1 + NFATS * SPF
        img.replaceSubrange((lba * SECTOR)..<((lba + ROOT_SECTORS) * SECTOR),
                            with: rootBytes)
        return img
    }
}

// MARK: - CONFIG.SYS scan

let CONFIG_NAME: [UInt8] = Array("CONFIG  SYS".utf8)

// Human68k CONFIG.SYS directives that Halfling68k does not act on.
// {v} is replaced by the value text after '='.
let CONFIG_WARNINGS: [(String, String)] = [
    ("device", "DEVICE={v} は読み込まれません（デバイスドライバは組み込まれません）"),
    ("exconfig", "EXCONFIG={v} のプログラムは実行されません"),
    ("program", "PROGRAM={v} は実行されません"),
    ("envset", "ENVSET={v} は無視されます（環境変数は設定されません）"),
    ("shell", "SHELL={v} は無視されます（Halfling は内蔵シェルを使います）"),
    ("title", "TITLE={v} は無視されます（ファイルは読み込まれません）"),
    ("key", "KEY={v} は無視されます（ファイルは読み込まれません）"),
    ("uskcg", "USKCG={v} は無視されます（ファイルは読み込まれません）"),
    ("bell", "BELL={v} は無視されます（ファイルは読み込まれません）"),
    ("files", "FILES={v} は無視されます"),
    ("buffers", "BUFFERS={v} は無視されます"),
    ("lastdrive", "LASTDRIVE={v} は無視されます"),
    ("process", "PROCESS={v} は無視されます"),
    ("share", "SHARE={v} は無視されます"),
    ("common", "COMMON={v} は無視されます"),
    ("break", "BREAK={v} は無視されます"),
    ("verify", "VERIFY={v} は無視されます"),
    ("newfat", "NEWFAT={v} は無視されます"),
    ("fflush", "FFLUSH={v} は無視されます"),
    ("dirsch", "DIRSCH={v} は無視されます"),
    ("ctty", "CTTY={v} は無視されます"),
    ("romdb", "ROMDB={v} は無視されます"),
    ("scsidev", "SCSIDEV={v} は無視されます"),
    ("off", "OFF={v} は無視されます"),
]

// Line matching mirrors Human68k's own parser: tabs become spaces,
// the keyword must start at the beginning of the line (leading
// whitespace means Human itself ignores the line), matching is
// case-insensitive, and '=' is required after optional spaces.
// Returns warning strings in file order.
func scanConfig(_ nodes: [Node]) -> [String] {
    guard let node = nodes.first(where: { $0.children == nil && $0.name11 == CONFIG_NAME }),
          let data = node.data, !data.isEmpty else {
        return []
    }
    let text = String(bytes: data, encoding: .shiftJIS)
        ?? String(decoding: data, as: UTF8.self)
    var warnings: [String] = []
    // Human's line reader treats both LF and Ctrl-Z as line terminators.
    for raw in text.replacingOccurrences(of: "\u{1a}", with: "\n")
            .components(separatedBy: "\n") {
        var line = raw.replacingOccurrences(of: "\t", with: " ")
        if line.hasSuffix("\r") { line = String(line.dropLast()) }
        let low = line.lowercased()
        for (kw, tmpl) in CONFIG_WARNINGS {
            guard low.hasPrefix(kw) else { continue }
            let rest = line.dropFirst(kw.count).drop(while: { $0 == " " })
            guard rest.first == "=" else { continue }
            let value = String(rest.dropFirst())
                .trimmingCharacters(in: .whitespaces)
            warnings.append(tmpl.replacingOccurrences(of: "{v}", with: value))
            break
        }
    }
    return warnings
}

// MARK: - Conversion

func fatStamp(_ date: Date) -> [UInt8] {
    let cal = Calendar.current
    let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second],
                               from: date)
    let year = min(max(c.year ?? 1980, 1980), 2107)
    let fdate = ((year - 1980) << 9) | ((c.month ?? 1) << 5) | (c.day ?? 1)
    let ftime = ((c.hour ?? 0) << 11) | ((c.minute ?? 0) << 5) | ((c.second ?? 0) / 2)
    var s = [UInt8](repeating: 0, count: 12)
    s[0] = UInt8(ftime & 0xFF); s[1] = UInt8((ftime >> 8) & 0xFF)
    s[2] = UInt8(fdate & 0xFF); s[3] = UInt8((fdate >> 8) & 0xFF)
    s[4] = s[2]; s[5] = s[3]
    s[8] = s[0]; s[9] = s[1]
    s[10] = s[2]; s[11] = s[3]
    return s
}

struct ConvertResult {
    let image: [UInt8]
    let dropped: [String]
    let keptCount: Int
    let warnings: [String]
}

func displayName(_ name11: [UInt8]) -> String {
    let stem = String(bytes: Array(name11[0..<8]), encoding: .shiftJIS) ?? ""
    let ext = String(bytes: Array(name11[8..<11]), encoding: .shiftJIS) ?? ""
    let s = stem.trimmingCharacters(in: .whitespaces)
    let x = ext.trimmingCharacters(in: .whitespaces)
    return x.isEmpty ? s : "\(s).\(x)"
}

func convert(src: [UInt8], boot: [UInt8], shell: [UInt8],
             shellDate: Date) throws -> ConvertResult {
    let img = try SourceImage(src)
    let (label, nodes) = extractTree(img)

    var kept: [Node] = []
    var dropped: [String] = []
    for node in nodes {
        if node.children == nil && DROP_NAMES.contains(node.name11) {
            dropped.append(displayName(node.name11))
        } else {
            kept.append(node)
        }
    }
    guard !dropped.isEmpty else {
        throw SwapError.message(
            "ルートに HUMAN.SYS / COMMAND.X が見つかりません。Human68kの起動ディスクではないようです")
    }

    let b = Builder(boot: boot)
    if let label = label {
        b.root.append(label)
    }
    let cl = try b.allocChain(shell)
    b.root.append(Builder.entry(name11: SHELL_NAME, longname: [], attr: 0x20,
                                stamp: fatStamp(shellDate), cluster: cl,
                                size: shell.count))
    for node in kept {
        try b.addNode(&b.root, node, 0)
    }
    guard b.root.count <= ROOT_ENTRIES else {
        throw SwapError.message("ルートディレクトリのファイル数が上限を超えています")
    }
    return ConvertResult(image: b.finish(), dropped: dropped,
                         keptCount: kept.count, warnings: scanConfig(nodes))
}

// MARK: - App

var logView: NSTextView!

func log(_ line: String) {
    DispatchQueue.main.async {
        logView.textStorage?.append(NSAttributedString(string: line + "\n"))
        logView.scrollToEndOfDocument(nil)
    }
}

func resourceBytes(_ name: String, _ ext: String) -> (bytes: [UInt8], date: Date)? {
    guard let url = Bundle.main.url(forResource: name, withExtension: ext) else {
        return nil
    }
    guard let data = try? Data(contentsOf: url) else { return nil }
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    let date = (attrs?[.modificationDate] as? Date) ?? Date()
    return ([UInt8](data), date)
}

func convertFile(_ url: URL) {
    let name = url.lastPathComponent
    guard let bootRes = resourceBytes("boot", "bin"),
          let shellRes = resourceBytes("halfling", "bin") else {
        log("✗ \(name): リソース（boot.bin / halfling.bin）が見つかりません")
        return
    }
    guard bootRes.bytes.count == SECTOR else {
        log("✗ \(name): boot.bin のサイズが不正です")
        return
    }
    let outURL = url.deletingLastPathComponent()
        .appendingPathComponent(url.deletingPathExtension().lastPathComponent
                                + "_halfling.xdf")
    if FileManager.default.fileExists(atPath: outURL.path) {
        let alert = NSAlert()
        alert.messageText = "\(outURL.lastPathComponent) は既にあります"
        alert.informativeText = "上書きしますか？"
        alert.addButton(withTitle: "上書き")
        alert.addButton(withTitle: "スキップ")
        if alert.runModal() != .alertFirstButtonReturn {
            log("− \(name): スキップしました（出力先が既にあります）")
            return
        }
    }
    do {
        let src = [UInt8](try Data(contentsOf: url))
        let r = try convert(src: src, boot: bootRes.bytes,
                            shell: shellRes.bytes, shellDate: shellRes.date)
        try Data(r.image).write(to: outURL)
        log("✓ \(name) → \(outURL.lastPathComponent)"
            + "（削除: \(r.dropped.joined(separator: ", "))、残り \(r.keptCount) 件）")
        if !r.warnings.isEmpty {
            log("⚠ \(name): CONFIG.SYS の次の項目は Halfling68k では動作しません")
            for w in r.warnings {
                log("  - \(w)")
            }
        }
    } catch let e as SwapError {
        log("✗ \(name): \(e.description)")
    } catch {
        log("✗ \(name): \(error.localizedDescription)")
    }
}

func convertFiles(_ urls: [URL]) {
    for url in urls { convertFile(url) }
}

final class DropView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 8, dy: 8)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.lineWidth = 1.5
        NSColor.secondaryLabelColor.setStroke()
        path.stroke()
        let text = "XDFファイルをここにドロップ"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                              y: (bounds.height - size.height) / 2),
                  withAttributes: attrs)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard
                .readObjects(forClasses: [NSURL.self]) as? [URL],
              !urls.isEmpty else { return false }
        convertFiles(urls)
        return true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "ファイルを開く…",
                        action: #selector(openPanel), keyEquivalent: "o")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "HalflingSwap を終了",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = menu

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "HalflingSwap — Human68k → Halfling68k"
        window.center()

        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        let drop = DropView(frame: NSRect(x: 16, y: 220, width: 528, height: 120))
        drop.autoresizingMask = [.width, .minYMargin]
        content.addSubview(drop)

        let note = NSTextField(labelWithString:
            "HUMAN.SYS と COMMAND.X を Halfling68k（HALFLING.SYS＋ブートセクタ）に置き換えたイメージを、元のファイルと同じ場所に「〜_halfling.xdf」として書き出します。CONFIG.SYS は Halfling では読み込まれないため、.SYS ドライバは動作しません。")
        note.frame = NSRect(x: 16, y: 168, width: 528, height: 44)
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 3
        note.autoresizingMask = [.width, .minYMargin]
        content.addSubview(note)

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 16, width: 528, height: 144))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autoresizingMask = [.width, .height]
        logView = NSTextView(frame: scroll.bounds)
        logView.isEditable = false
        logView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.autoresizingMask = [.width, .height]
        scroll.documentView = logView
        content.addSubview(scroll)

        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        log("Halfling68k 0.2（boot.bin / halfling.bin）を内蔵しています。標準2HDのXDFのみ対応。")
    }

    @objc func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "変換するXDFファイルを選んでください"
        if panel.runModal() == .OK {
            convertFiles(panel.urls)
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        convertFiles(filenames.map { URL(fileURLWithPath: $0) })
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}

let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate
app.run()
