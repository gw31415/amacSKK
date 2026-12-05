// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import UniformTypeIdentifiers

/**
 * 設定を `~/.config/amacskk/config.toml` から読む。
 *
 * ファイルの最上位のキーは UserDefaults のキーそのもので (`selectCandidateKeys = "AOEUIDHTN"`)、
 * テーブルは辞書、テーブルの配列は辞書の配列 (`[[dateConversions.conversions]]`) になる。
 * 起動時と、ファイルが変わったときに UserDefaults に書き込む。設定画面の代わりに、メニューの「設定…」はこのファイルをエディタで開く。
 *
 * 辞書はいつも neoskkd (EGDP) を引く前提で、ほかの辞書の設定 (ファイル辞書・skkserv) や
 * ユーザー辞書の iCloud 同期・プライベートモード (neoskkd の側で決める) の設定は書けない (``unusedKeys``)。書いても無視し、既定値 (使わない) にする。
 * neoskkd の設定は `[neoskkd]` に書く (`socket = "~/.local/state/neoskkd/neoskkd.sock"`)。
 *
 * - ファイルに書いたキーだけを UserDefaults に書く。書かなかったキーはこれまでの値 (なければ既定値) のまま。
 * - 前に書いたキーをファイルから消すと、UserDefaults からも消して既定値に戻す。
 * - 変わったキーのうち設定画面の iCloud 同期と同じ方法で反映できるものはその場で反映し、
 *   それ以外のキーが変わったときは macSKK を終了して読み直させる (入力メソッドは次の入力で立ち上がり直す)。
 */
@MainActor final class TOMLConfig {
    static let shared = TOMLConfig()

    /// 前にファイルから書いたキーの一覧を覚える UserDefaults のキー
    nonisolated static let appliedKeysKey = "tomlConfigAppliedKeys"

    /// neoskkd を使う前提で要らない設定。ファイルに書いても無視し、UserDefaults からも消して既定値にする
    nonisolated static let unusedKeys = [
        UserDefaultsKeys.dictionaries,
        UserDefaultsKeys.skkservClient,
        UserDefaultsKeys.skkservAutoDisableThreshold,
        UserDefaultsKeys.findCompletionFromAllDicts,
        UserDefaultsKeys.syncSettingsWithiCloud,
        UserDefaultsKeys.syncedSettingsCategories,
        UserDefaultsKeys.syncUserDictWithiCloud,
        // プライベートモードは neoskkd の側で決める
        UserDefaultsKeys.privateMode,
        UserDefaultsKeys.ignoreUserDictInPrivateMode,
        EGDPDict.enabledKey,
        EGDPDict.socketPathKey,
    ]

    /**
     * ファイルの内容を UserDefaults に書く値にする。
     *
     * ``unusedKeys`` は除き、`[neoskkd]` の `socket` は ``EGDPDict/socketPathKey`` にする (先頭の `~` はホーム)。
     *
     * - Returns: UserDefaults に書く値と、無視したキー
     */
    nonisolated static func userDefaultsValues(from table: [String: Any]) -> (values: [String: Any], ignored: [String]) {
        var values = table
        var ignored: [String] = []
        for key in unusedKeys where values.removeValue(forKey: key) != nil {
            ignored.append(key)
        }
        if let neoskkd = values.removeValue(forKey: "neoskkd") {
            if let neoskkd = neoskkd as? [String: Any] {
                for (key, value) in neoskkd {
                    if key == "socket", let socket = value as? String {
                        values[EGDPDict.socketPathKey] = socket.hasPrefix("~/") ? homeDirectory + socket.dropFirst() : socket
                    } else {
                        ignored.append("neoskkd.\(key)")
                    }
                }
            } else {
                ignored.append("neoskkd")
            }
        }
        return (values, ignored)
    }

    /// 本当のホーム。App Sandbox の中では NSHomeDirectory() がコンテナを指す
    nonisolated static var homeDirectory: String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }

    /// `~/.config/amacskk/config.toml`
    nonisolated static var fileURL: URL {
        URL(filePath: homeDirectory).appending(path: ".config/amacskk/config.toml")
    }

    private var lastModified: Date?
    private var timer: Timer?
    /// 変わった設定をその場で反映するのに使う
    private weak var settingsViewModel: SettingsViewModel?

    /// ファイルの設定を UserDefaults に書く。
    ///
    /// - Returns: 値が変わったキー。ファイルがない・読めないときは空
    @discardableResult
    func applyToUserDefaults() -> [String] {
        let url = Self.fileURL
        lastModified = Self.modificationDate(of: url)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        let table: [String: Any]
        do {
            table = try TOML.parse(text)
        } catch {
            logger.error("\(url.path, privacy: .public) を読めませんでした: \(String(describing: error), privacy: .public)")
            return []
        }
        let (values, ignored) = Self.userDefaultsValues(from: table)
        if !ignored.isEmpty {
            logger.warning("\(url.path, privacy: .public) の使わない設定を無視します: \(ignored.sorted().joined(separator: ", "), privacy: .public)")
        }
        let defaults = UserDefaults.app
        var changed: [String] = []
        for (key, value) in values {
            if let current = defaults.object(forKey: key), (current as AnyObject).isEqual(value) {
                continue
            }
            defaults.set(value, forKey: key)
            changed.append(key)
        }
        // 前にファイルから書いたのに消されたキーは既定値に戻す
        let previous = defaults.stringArray(forKey: Self.appliedKeysKey) ?? []
        for key in previous where values[key] == nil && !Self.unusedKeys.contains(key) {
            defaults.removeObject(forKey: key)
            changed.append(key)
        }
        // 使わない設定は、前の版やファイルで書かれていても既定値 (使わない) に戻す
        for key in Self.unusedKeys where values[key] == nil && defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?[key] != nil {
            defaults.removeObject(forKey: key)
            changed.append(key)
        }
        defaults.set(values.keys.sorted(), forKey: Self.appliedKeysKey)
        if !changed.isEmpty {
            logger.log("\(url.path, privacy: .public) から設定を読みました: \(changed.sorted().joined(separator: ", "), privacy: .public)")
        }
        return changed
    }

    /// ファイルが変わったら読み直して反映する。2秒ごとに更新日時を見る。
    func watch(settingsViewModel: SettingsViewModel) {
        self.settingsViewModel = settingsViewModel
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadIfModified()
            }
        }
    }

    private func reloadIfModified() {
        guard Self.modificationDate(of: Self.fileURL) != lastModified, let settingsViewModel else { return }
        // neoskkd のソケットは接続のたびに読むのでそのまま効く
        let changed = applyToUserDefaults().filter { $0 != EGDPDict.socketPathKey }
        // iCloud 同期と同じ方法で反映できないキーがあれば終了して読み直させる
        let needsRelaunch = changed.contains { !settingsViewModel.applySyncedValue(key: $0) }
        if needsRelaunch {
            logger.log("設定を反映するため macSKK を終了します")
            NSApp.terminate(nil)
        }
    }

    /// 設定ファイルを既定のエディタで開く。ファイルがなければ作る。
    ///
    /// - Returns: 開けたかどうか
    @discardableResult
    func openInEditor() -> Bool {
        let url = Self.fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.template.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                logger.error("\(url.path, privacy: .public) を作れませんでした: \(String(describing: error), privacy: .public)")
                return false
            }
        }
        // .toml に結びついたアプリ、なければテキストの既定のアプリで開く
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url)
                ?? NSWorkspace.shared.urlForApplication(toOpen: .plainText) else {
            return NSWorkspace.shared.open(url)
        }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                logger.error("設定ファイルを開けませんでした: \(String(describing: error), privacy: .public)")
            }
        }
        return true
    }

    nonisolated private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    nonisolated static let template = """
        # macSKK の設定。最上位のキーは UserDefaults のキー (macSKK/Settings/UserDefaultsKeys.swift) と同じ。
        # 保存すると反映される。キーを消すと既定値に戻る。
        # 辞書はいつも neoskkd を引くので、ファイル辞書・skkserv・iCloud 同期の設定は書けない。
        #
        # selectCandidateKeys = "123456789"
        # showAnnotation = true
        #
        # [neoskkd]
        # socket = "~/.local/state/neoskkd/neoskkd.sock"

        """
}

/// TOML v1.0 の読み込み。値は UserDefaults に入れられる型 (String・Int・Double・Bool・Date・配列・辞書) にする。
/// 日付のないローカルの日時・時刻は文字列のまま返す。
enum TOML {
    struct ParseError: Error, CustomStringConvertible {
        let line: Int
        let message: String
        var description: String { "\(line) 行目: \(message)" }
    }

    static func parse(_ text: String) throws -> [String: Any] {
        var parser = Parser(text)
        return try parser.parseDocument()
    }

    /// テーブル。定義済みかどうかを覚えるため参照型で組み立て、最後に辞書にする。
    private final class Table {
        var values: [String: Value] = [:]
        /// [a] で明示的に定義した
        var defined = false
        /// インラインテーブル・値として書いた (後から足せない)
        var sealed = false

        var plist: [String: Any] {
            values.mapValues(\.plist)
        }
    }

    private enum Value {
        case scalar(Any)
        case table(Table)
        case array([Value])
        /// [[a]] で作った配列
        case tableArray([Table])

        var plist: Any {
            switch self {
            case .scalar(let v): return v
            case .table(let t): return t.plist
            case .array(let vs): return vs.map(\.plist)
            case .tableArray(let ts): return ts.map(\.plist)
            }
        }
    }

    private struct Parser {
        let chars: [Character]
        var pos = 0
        var line = 1

        init(_ text: String) {
            chars = Array(text)
        }

        func error(_ message: String) -> ParseError {
            ParseError(line: line, message: message)
        }

        var atEnd: Bool { pos >= chars.count }
        var peek: Character? { atEnd ? nil : chars[pos] }

        mutating func advance() {
            if chars[pos] == "\n" || chars[pos] == "\r\n" { line += 1 }
            pos += 1
        }

        mutating func skipSpaces() {
            while let c = peek, c == " " || c == "\t" { advance() }
        }

        /// 空白・コメント・改行を読み飛ばす
        mutating func skipBlank() {
            while let c = peek {
                if c == " " || c == "\t" || c == "\n" || c == "\r\n" || c == "\r" {
                    advance()
                } else if c == "#" {
                    skipComment()
                } else {
                    break
                }
            }
        }

        mutating func skipComment() {
            while let c = peek, c != "\n", c != "\r\n" { advance() }
        }

        /// 行の終わり (空白・コメントのあと)
        mutating func expectLineEnd() throws {
            skipSpaces()
            if peek == "#" { skipComment() }
            guard let c = peek else { return }
            guard c == "\n" || c == "\r\n" || c == "\r" else {
                throw error("行の終わりに余計な文字 \(c) があります")
            }
            advance()
        }

        mutating func parseDocument() throws -> [String: Any] {
            let root = Table()
            root.defined = true
            var current = root
            while true {
                skipBlank()
                guard let c = peek else { break }
                if c == "[" {
                    advance()
                    let isArray = peek == "["
                    if isArray { advance() }
                    skipSpaces()
                    let keys = try parseKey()
                    skipSpaces()
                    guard peek == "]" else { throw error("] がありません") }
                    advance()
                    if isArray {
                        guard peek == "]" else { throw error("]] がありません") }
                        advance()
                        current = try appendTableArray(root, keys)
                    } else {
                        current = try defineTable(root, keys)
                    }
                    try expectLineEnd()
                } else {
                    let keys = try parseKey()
                    skipSpaces()
                    guard peek == "=" else { throw error("= がありません") }
                    advance()
                    skipSpaces()
                    let value = try parseValue()
                    try set(current, keys, value)
                    try expectLineEnd()
                }
            }
            return root.plist
        }

        // MARK: テーブル

        /// keys の途中のテーブルをたどる (なければ作る)。配列のテーブルは最後の要素。
        func descend(_ table: Table, _ key: String) throws -> Table {
            switch table.values[key] {
            case nil:
                let t = Table()
                table.values[key] = .table(t)
                return t
            case .table(let t):
                if t.sealed { throw error("\(key) はインラインテーブルなので足せません") }
                return t
            case .tableArray(let ts):
                return ts[ts.count - 1]
            default:
                throw error("\(key) はテーブルではありません")
            }
        }

        func defineTable(_ root: Table, _ keys: [String]) throws -> Table {
            var t = root
            for key in keys.dropLast() {
                t = try descend(t, key)
            }
            let last = keys[keys.count - 1]
            if case .tableArray = t.values[last] {
                throw error("[\(keys.joined(separator: "."))] は配列のテーブルです")
            }
            let table = try descend(t, last)
            if table.defined { throw error("[\(keys.joined(separator: "."))] が2回定義されています") }
            table.defined = true
            return table
        }

        func appendTableArray(_ root: Table, _ keys: [String]) throws -> Table {
            var t = root
            for key in keys.dropLast() {
                t = try descend(t, key)
            }
            let last = keys[keys.count - 1]
            let table = Table()
            table.defined = true
            switch t.values[last] {
            case nil:
                t.values[last] = .tableArray([table])
            case .tableArray(var ts):
                ts.append(table)
                t.values[last] = .tableArray(ts)
            default:
                throw error("\(keys.joined(separator: ".")) は配列のテーブルではありません")
            }
            return table
        }

        func set(_ table: Table, _ keys: [String], _ value: Value) throws {
            var t = table
            for key in keys.dropLast() {
                switch t.values[key] {
                case nil:
                    let child = Table()
                    child.defined = true
                    t.values[key] = .table(child)
                    t = child
                case .table(let child) where !child.sealed:
                    t = child
                default:
                    throw error("\(keys.joined(separator: ".")) に値を入れられません")
                }
            }
            let last = keys[keys.count - 1]
            if t.values[last] != nil { throw error("\(keys.joined(separator: ".")) が2回定義されています") }
            t.values[last] = value
        }

        // MARK: キー

        mutating func parseKey() throws -> [String] {
            var keys: [String] = []
            while true {
                skipSpaces()
                guard let c = peek else { throw error("キーがありません") }
                if c == "\"" {
                    advance()
                    keys.append(try parseBasicString())
                } else if c == "'" {
                    advance()
                    keys.append(try parseLiteralString())
                } else {
                    var key = ""
                    while let c = peek, c.isASCII, c.isLetter || c.isNumber || c == "_" || c == "-" {
                        key.append(c)
                        advance()
                    }
                    if key.isEmpty { throw error("キーに使えない文字 \(c) があります") }
                    keys.append(key)
                }
                skipSpaces()
                if peek == "." {
                    advance()
                } else {
                    return keys
                }
            }
        }

        // MARK: 値

        mutating func parseValue() throws -> Value {
            guard let c = peek else { throw error("値がありません") }
            switch c {
            case "\"":
                if lookahead("\"\"\"") {
                    pos += 3
                    return .scalar(try parseMultilineBasicString())
                }
                advance()
                return .scalar(try parseBasicString())
            case "'":
                if lookahead("'''") {
                    pos += 3
                    return .scalar(try parseMultilineLiteralString())
                }
                advance()
                return .scalar(try parseLiteralString())
            case "[":
                advance()
                return try parseArray()
            case "{":
                advance()
                return try parseInlineTable()
            default:
                return .scalar(try parseBareValue())
            }
        }

        func lookahead(_ s: String) -> Bool {
            let cs = Array(s)
            guard pos + cs.count <= chars.count else { return false }
            return Array(chars[pos..<pos + cs.count]) == cs
        }

        mutating func parseEscape() throws -> String {
            guard let c = peek else { throw error("文字列が閉じていません") }
            advance()
            switch c {
            case "b": return "\u{08}"
            case "t": return "\t"
            case "n": return "\n"
            case "f": return "\u{0C}"
            case "r": return "\r"
            case "e": return "\u{1B}"
            case "\"": return "\""
            case "\\": return "\\"
            case "u", "U":
                let n = c == "u" ? 4 : 8
                guard pos + n <= chars.count,
                      let code = UInt32(String(chars[pos..<pos + n]), radix: 16),
                      let scalar = Unicode.Scalar(code) else {
                    throw error("\\\(c) のあとが正しい文字コードではありません")
                }
                pos += n
                return String(Character(scalar))
            default:
                throw error("\\\(c) は使えないエスケープです")
            }
        }

        mutating func parseBasicString() throws -> String {
            var s = ""
            while true {
                guard let c = peek, c != "\n", c != "\r\n" else { throw error("文字列が閉じていません") }
                advance()
                if c == "\"" { return s }
                if c == "\\" {
                    s += try parseEscape()
                } else {
                    s.append(c)
                }
            }
        }

        mutating func parseLiteralString() throws -> String {
            var s = ""
            while true {
                guard let c = peek, c != "\n", c != "\r\n" else { throw error("文字列が閉じていません") }
                advance()
                if c == "'" { return s }
                s.append(c)
            }
        }

        /// 開きの直後の改行は含めない
        mutating func skipFirstNewline() {
            if peek == "\n" || peek == "\r\n" { advance() }
        }

        mutating func parseMultilineBasicString() throws -> String {
            skipFirstNewline()
            var s = ""
            while true {
                guard let c = peek else { throw error("文字列が閉じていません") }
                if lookahead("\"\"\"") {
                    pos += 3
                    // 閉じの直前の引用符は2つまで中身に含められる
                    while peek == "\"" {
                        s.append("\"")
                        advance()
                    }
                    return s
                }
                advance()
                if c == "\\" {
                    // 行末のバックスラッシュは改行とその後の空白を飛ばす
                    var p = pos
                    while p < chars.count, chars[p] == " " || chars[p] == "\t" { p += 1 }
                    if p < chars.count, chars[p] == "\n" || chars[p] == "\r\n" {
                        while let d = peek, d == " " || d == "\t" || d == "\n" || d == "\r\n" { advance() }
                    } else {
                        s += try parseEscape()
                    }
                } else {
                    s.append(c)
                }
            }
        }

        mutating func parseMultilineLiteralString() throws -> String {
            skipFirstNewline()
            var s = ""
            while true {
                guard let c = peek else { throw error("文字列が閉じていません") }
                if lookahead("'''") {
                    pos += 3
                    while peek == "'" {
                        s.append("'")
                        advance()
                    }
                    return s
                }
                advance()
                s.append(c)
            }
        }

        mutating func parseArray() throws -> Value {
            var values: [Value] = []
            while true {
                skipBlank()
                guard let c = peek else { throw error("配列が閉じていません") }
                if c == "]" {
                    advance()
                    return .array(values)
                }
                values.append(try parseValue())
                skipBlank()
                if peek == "," {
                    advance()
                } else if peek == "]" {
                    advance()
                    return .array(values)
                } else {
                    throw error("配列の要素の区切りに , がありません")
                }
            }
        }

        mutating func parseInlineTable() throws -> Value {
            let table = Table()
            table.defined = true
            skipSpaces()
            if peek == "}" {
                advance()
                table.sealed = true
                return .table(table)
            }
            while true {
                skipSpaces()
                let keys = try parseKey()
                skipSpaces()
                guard peek == "=" else { throw error("= がありません") }
                advance()
                skipSpaces()
                try set(table, keys, try parseValue())
                skipSpaces()
                if peek == "," {
                    advance()
                } else if peek == "}" {
                    advance()
                    table.sealed = true
                    return .table(table)
                } else {
                    throw error("インラインテーブルの区切りに , がありません")
                }
            }
        }

        /// true・false・数・日時
        mutating func parseBareValue() throws -> Any {
            var s = ""
            while let c = peek, !(c == "," || c == "]" || c == "}" || c == "#" || c == "\n" || c == "\r\n" || c == "\t") {
                // 日時の日付と時刻の間の空白 ("1979-05-27 07:32:00Z") は続けて読む
                if c == " " {
                    if s.count == 10, s.contains("-"), pos + 1 < chars.count, chars[pos + 1].isNumber {
                        s.append("T")
                        advance()
                        continue
                    }
                    break
                }
                s.append(c)
                advance()
            }
            if s == "true" { return true }
            if s == "false" { return false }
            if s.isEmpty { throw error("値がありません") }
            if let n = Self.integer(s) { return n }
            if let d = Self.float(s) { return d }
            if let date = Self.dateTime(s) { return date }
            if s.first?.isNumber == true, s.contains(":") || s.contains("-") {
                // ローカルの日時・日付・時刻
                return s
            }
            throw error("\(s) は値として読めません")
        }

        static func integer(_ s: String) -> Int? {
            var t = s
            if t.contains("__") || t.hasPrefix("_") || t.hasSuffix("_") { return nil }
            t = t.replacingOccurrences(of: "_", with: "")
            for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] where t.hasPrefix(prefix) {
                return Int(t.dropFirst(2), radix: radix)
            }
            let digits = t.hasPrefix("+") || t.hasPrefix("-") ? String(t.dropFirst()) : t
            if digits.count > 1 && digits.hasPrefix("0") { return nil }
            return Int(t)
        }

        static func float(_ s: String) -> Double? {
            switch s {
            case "inf", "+inf": return .infinity
            case "-inf": return -.infinity
            case "nan", "+nan", "-nan": return .nan
            default:
                guard s.contains(".") || s.lowercased().contains("e") else { return nil }
                guard s.allSatisfy({ $0.isNumber || "+-._eE".contains($0) }) else { return nil }
                return Double(s.replacingOccurrences(of: "_", with: ""))
            }
        }

        static func dateTime(_ s: String) -> Date? {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: s) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: s)
        }
    }
}
