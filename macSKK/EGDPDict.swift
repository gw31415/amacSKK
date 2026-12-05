// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import InputMethodKit

/**
 * neoskkd を EGDP (Extended goda-skk Dictionary Protocol) で引く辞書。
 *
 * 有効にすると、ユーザー辞書 (skk-jisyo.utf8) の代わりに neoskkd がユーザー辞書を受け持つ。
 * 変換候補は neoskkd が前後の文脈で並べ替えたものをファイル辞書より先に出し、
 * 確定・単語登録・候補の削除は learn・register・purge で neoskkd に知らせる。
 * ローカルのユーザー辞書は読み書きしない (学習した語を無条件に先頭に置かないため)。
 *
 * 仕様は https://github.com/gw31415/neoskkd/blob/main/docs/protocol.md
 */
final class EGDPDict: Sendable {
    /// UserDefaults.app のキー。trueで有効
    nonisolated static let enabledKey = "egdpEnabled"
    /// UserDefaults.app のキー。ソケットのパスを変えるとき
    nonisolated static let socketPathKey = "egdpSocketPath"
    /// neoskkd がユーザー辞書を分けるクライアント名
    nonisolated static let client = "macskk"
    /// 注釈の辞書ID
    nonisolated static let dictId = "neoskkd"

    nonisolated private static let instance = EGDPDict(connection: Connection(path: { defaultSocketPath }))

    /// ユニットテストで使う辞書。テストは並列に複数のプロセスで動き UserDefaults を共有するので、設定ではなくこれで有効にする
    nonisolated(unsafe) static var testInstance: EGDPDict?

    /// 有効なときの辞書。無効ならnil
    nonisolated static var shared: EGDPDict? {
        if isTest() { return testInstance }
        return UserDefaults.app.bool(forKey: enabledKey) ? instance : nil
    }

    /// 文脈を読む入力先。キーを処理するたびに InputController が設定する
    @MainActor weak static var textInput: (any IMKTextInput)?

    private let connection: Connection

    init(connection: Connection) {
        self.connection = connection
    }

    /// ソケットのパス。`$XDG_RUNTIME_DIR/neoskkd.sock`、なければ `~/.local/state/neoskkd/neoskkd.sock`。
    /// App Sandbox の中では NSHomeDirectory() がコンテナを指すため、本当のホームを引く。
    nonisolated static var defaultSocketPath: String {
        if let path = UserDefaults.app.string(forKey: socketPathKey), !path.isEmpty {
            return path
        }
        if let dir = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], !dir.isEmpty {
            return (dir as NSString).appendingPathComponent("neoskkd.sock")
        }
        let home: String
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            home = String(cString: dir)
        } else {
            home = NSHomeDirectory()
        }
        return home + "/.local/state/neoskkd/neoskkd.sock"
    }

    // MARK: 文脈

    /// 読みの前後の文字列
    struct Context: Sendable {
        var before: String?
        var after: String?
    }

    /// 入力中の読み (マークされた範囲) の前後を入力先から読む。無効ならnil。
    /// neoskkd が文を切り出すので、前後それぞれ最大100文字 (UTF-16) を渡す。
    @MainActor static func currentContext() -> Context? {
        guard shared != nil else { return nil }
        guard let textInput else { return Context() }
        var range = textInput.markedRange()
        if range.location == NSNotFound {
            range = textInput.selectedRange()
        }
        guard range.location != NSNotFound else { return Context() }
        let start = max(0, range.location - 100)
        let before = textInput.attributedSubstring(from: NSRange(location: start, length: range.location - start))?.string
        let end = range.location + range.length
        let length = min(100, max(0, textInput.length() - end))
        let after = length > 0 ? textInput.attributedSubstring(from: NSRange(location: end, length: length))?.string : nil
        return Context(before: before, after: after)
    }

    // MARK: 引く

    /// 辞書を引くための値。``UserDict/Snapshot`` のユーザー辞書の代わりに置く。
    ///
    /// - Parameters:
    ///   - context: 変換のときは読みの前後。補完のときはnil
    ///   - noUser: neoskkd のユーザー辞書を使わない (プライベートモードでユーザー辞書を参照しないとき)
    func session(context: Context?, noUser: Bool) -> Session {
        Session(dict: self, context: context, noUser: noUser)
    }

    struct Session: SearchableDict {
        let dict: EGDPDict
        let context: Context?
        let noUser: Bool

        nonisolated func words(of yomi: String) -> [Word]? {
            refer(yomi, option: nil)
        }

        nonisolated func refer(_ yomi: String, option: DictReferringOption?) -> [Word] {
            var request = Request(op: "lookup")
            switch option {
            case .prefix:
                request.word = yomi + ">"
            case .suffix:
                request.word = ">" + yomi
            case .okuri(let okuri):
                request.word = yomi
                request.okuri = okuri
            case nil:
                request.word = yomi
            }
            request.type = EGDPDict.type(of: request.word!)
            request.before = context?.before
            request.after = context?.after
            request.noUser = noUser ? true : nil
            guard let response = dict.connection.send(request) else { return [] }
            return (response.candidates ?? []).compactMap { candidate in
                // Lispの式は評価しない ((concat ...) は neoskkd がほどいて返す)
                if candidate.kind == "lisp" { return nil }
                return Word(candidate.text,
                            annotation: candidate.annotation.map { Annotation(dictId: EGDPDict.dictId, text: $0) })
            }
        }

        nonisolated func reverseRefer(_ word: String) -> String? {
            dict.reverseRefer(word)
        }

        nonisolated func findCompletions(prefix: String) -> [String] {
            guard !prefix.isEmpty else { return [] }
            var request = Request(op: "complete")
            request.prefix = prefix
            request.n = 100
            request.noUser = noUser ? true : nil
            guard let response = dict.connection.send(request) else { return [] }
            return (response.entries ?? []).map(\.word).filter { $0 != prefix && !$0.contains("#") }
        }

        var saveToUserDict: Bool { true }
        var entryCount: Int { 0 }
        var failedEntryCount: Int { 0 }
    }

    /// 選んだ文字列の読みをユーザー辞書から逆引きする。最後に確定した読みを返す。
    nonisolated func reverseRefer(_ word: String) -> String? {
        var request = Request(op: "reverse")
        request.candidate = Candidate(text: word)
        request.n = 1
        return connection.send(request)?.entries?.first?.word
    }

    // MARK: ユーザー辞書を変える

    enum Change: String {
        /// 変換・補完の候補を確定した
        case learn
        /// 単語登録した
        case register
        /// 候補をユーザー辞書から消した
        case purge
    }

    /**
     * 確定・単語登録・削除を neoskkd に知らせる。
     *
     * - Parameters:
     *   - yomi: SKK辞書の見出し。送りありは "きk"、数値変換は "だい#" の形
     *   - word: 変換候補。送りありは語幹、数値変換はテンプレート ("第#1")。okuri は打った送り仮名
     * - Returns: neoskkd が受け付けたかどうか
     */
    @discardableResult
    nonisolated func send(_ change: Change, yomi: String, word: Word) -> Bool {
        var request = Request(op: change.rawValue)
        request.type = Self.type(of: yomi)
        request.word = yomi
        request.okuri = word.okuri
        var candidate = Candidate(text: word.word)
        candidate.annotation = word.annotation?.text
        if yomi.contains("#") && word.word.contains("#") {
            candidate.kind = "numeric"
        }
        request.candidate = candidate
        guard let response = connection.send(request) else { return false }
        if let error = response.error {
            logger.error("neoskkd が \(change.rawValue, privacy: .public) を受け付けませんでした: \(error, privacy: .public)")
            return false
        }
        return true
    }

    /// 送りありの見出し ("きk") か。かなの後ろに送り仮名の子音 (英小文字) が1つ付いたもの。
    /// "abbrev" のような英字だけの見出しは送りなし。
    nonisolated static func type(of yomi: String) -> String {
        let scalars = Array(yomi.unicodeScalars)
        if scalars.count >= 2, let last = scalars.last, let prev = scalars.dropLast().last,
           ("a"..."z").contains(last), !prev.isASCII {
            return "ari"
        }
        return "nasi"
    }

    // MARK: 通信

    struct Candidate: Codable, Sendable {
        var text: String
        var annotation: String?
        var kind: String?
        var from: String?
    }

    struct Entry: Codable, Sendable {
        var type: String?
        var word: String
        var candidates: [Candidate]?
    }

    struct Request: Encodable, Sendable {
        var id: Int64 = 0
        var op: String
        var type: String?
        var word: String?
        var okuri: String?
        var before: String?
        var after: String?
        var client: String = EGDPDict.client
        var n: Int?
        var noUser: Bool?
        var prefix: String?
        var candidate: Candidate?

        enum CodingKeys: String, CodingKey {
            case id, op, type, word, okuri, before, after, client, n, prefix, candidate
            case noUser = "no_user"
        }
    }

    struct Response: Decodable, Sendable {
        var id: Int64
        var error: String?
        var candidates: [Candidate]?
        var entries: [Entry]?
    }

    /**
     * neoskkd への Unix ソケットの接続。使い回し、切れたらつなぎ直す。
     *
     * 1つの接続で問い合わせを1つずつ送り、同じ id の応答を待つ。応答が1秒以内に来なければ接続を閉じる。
     * つながらなかったときや待ちきれなかったときは、キー入力を止めないよう3秒間は問い合わせない。
     */
    final class Connection: @unchecked Sendable {
        /// つなぐときに引くソケットのパス
        let path: @Sendable () -> String
        private let lock = NSLock()
        private var fd: Int32 = -1
        /// つないでいるソケットのパス
        private var connectedPath: String?
        private var buffer = Data()
        private var lastID: Int64 = 0
        private var retryAfter = Date.distantPast
        private let timeout: TimeInterval
        private let encoder = JSONEncoder()
        private let decoder = JSONDecoder()

        init(path: @escaping @Sendable () -> String, timeout: TimeInterval = 1.0) {
            self.path = path
            self.timeout = timeout
        }

        deinit {
            if fd >= 0 { close(fd) }
        }

        func send(_ request: Request) -> Response? {
            lock.lock()
            defer { lock.unlock() }
            // 使い回した接続は neoskkd の再起動などで切れていることがあるので、一度だけつなぎ直して送り直す
            for attempt in 0..<2 {
                // ソケットのパスの設定が変わったらつなぎ直す
                if fd >= 0 && connectedPath != path() {
                    disconnect()
                }
                let reused = fd >= 0
                if !reused {
                    guard Date() >= retryAfter else { return nil }
                    guard open() else {
                        retryAfter = Date(timeIntervalSinceNow: 3)
                        return nil
                    }
                }
                lastID += 1
                var request = request
                request.id = lastID
                switch roundTrip(request) {
                case .success(let response):
                    return response
                case .failure(let error):
                    disconnect()
                    if case .timeout = error {
                        logger.log("neoskkd から応答が一定時間返りませんでした")
                        retryAfter = Date(timeIntervalSinceNow: 3)
                        return nil
                    }
                    if !reused || attempt > 0 {
                        logger.log("neoskkd との通信に失敗しました: \(String(describing: error), privacy: .public)")
                        retryAfter = Date(timeIntervalSinceNow: 3)
                        return nil
                    }
                }
            }
            return nil
        }

        private enum ConnectionError: Error {
            case write(Int32)
            case read(Int32)
            case closed
            case timeout
            case invalidResponse
        }

        private func open() -> Bool {
            let sock = socket(AF_UNIX, SOCK_STREAM, 0)
            guard sock >= 0 else { return false }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: addr.sun_path)
            let path = path()
            let fits = path.withCString { cPath in
                guard strlen(cPath) < capacity else { return false }
                withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                    _ = strlcpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), cPath, capacity)
                }
                return true
            }
            guard fits else {
                close(sock)
                logger.error("neoskkd のソケットのパスが長すぎます")
                return false
            }
            let result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else {
                logger.log("neoskkd に接続できません: \(String(cString: strerror(errno)), privacy: .public)")
                close(sock)
                return false
            }
            var on: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            fd = sock
            connectedPath = path
            buffer.removeAll()
            return true
        }

        private func disconnect() {
            if fd >= 0 {
                close(fd)
                fd = -1
            }
            buffer.removeAll()
        }

        private func roundTrip(_ request: Request) -> Result<Response, ConnectionError> {
            guard var line = try? encoder.encode(request) else { return .failure(.invalidResponse) }
            line.append(0x0a)
            let written = line.withUnsafeBytes { buf -> Int in
                var offset = 0
                while offset < buf.count {
                    let n = write(fd, buf.baseAddress! + offset, buf.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return -Int(errno)
                    }
                    offset += n
                }
                return offset
            }
            if written < 0 { return .failure(.write(Int32(-written))) }
            let deadline = Date(timeIntervalSinceNow: timeout)
            while true {
                // 遅れて届いた前の応答は読み飛ばす
                while let newline = buffer.firstIndex(of: 0x0a) {
                    let body = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if body.isEmpty { continue }
                    guard let response = try? decoder.decode(Response.self, from: body) else {
                        return .failure(.invalidResponse)
                    }
                    if response.id == request.id {
                        return .success(response)
                    }
                }
                if Date() >= deadline { return .failure(.timeout) }
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                let n = read(fd, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                } else if n == 0 {
                    return .failure(.closed)
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return .failure(.timeout)
                } else if errno != EINTR {
                    return .failure(.read(errno))
                }
            }
        }
    }
}
