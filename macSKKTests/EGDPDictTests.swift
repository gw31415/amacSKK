// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
import Combine

@testable import macSKK

/// neoskkd の代わりに EGDP の問い合わせを受けて決まった応答を返す Unix ソケットのサーバー
final class FakeEGDPServer: @unchecked Sendable {
    let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var _requests: [[String: Any]] = []
    private let respond: @Sendable ([String: Any]) -> [String: Any]

    /// 受け取った問い合わせ (JSON) を届いた順に
    var requests: [[String: Any]] {
        lock.withLock { _requests }
    }

    init(respond: @escaping @Sendable ([String: Any]) -> [String: Any]) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: String(UUID().uuidString.prefix(6))) // ソケットのパスは 104 バイトまで
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appending(path: "neoskkd.sock").path
        self.respond = respond
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            _ = path.withCString { strlcpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), $0, buf.count) }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let fd = fd
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    private func serve(_ client: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(client, &chunk, chunk.count)
            if n <= 0 { close(client); return }
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 0x0a) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                lock.withLock { _requests.append(request) }
                var response = respond(request)
                response["id"] = request["id"]
                var out = try! JSONSerialization.data(withJSONObject: response)
                out.append(0x0a)
                _ = out.withUnsafeBytes { write(client, $0.baseAddress!, $0.count) }
            }
        }
    }

    func stop() {
        shutdown(fd, SHUT_RDWR)
        close(fd)
        unlink(path)
    }
}

final class EGDPDictTests: XCTestCase {
    var server: FakeEGDPServer!

    override func setUp() async throws {
        server = try FakeEGDPServer { request in
            switch request["op"] as? String {
            case "lookup":
                if request["no_user"] as? Bool == true {
                    return ["candidates": [["text": "公園", "kind": "word", "from": "dict"]]]
                }
                switch request["word"] as? String {
                case "こうえん":
                    return ["candidates": [["text": "講演", "annotation": "lecture", "kind": "word", "from": "user"],
                                           ["text": "公園", "kind": "word", "from": "dict"],
                                           ["text": "(skk-version)", "kind": "lisp", "from": "dict"]]]
                case "きk":
                    return ["candidates": [["text": "効", "kind": "word", "from": "dict"], ["text": "聞", "kind": "word", "from": "dict"]]]
                case "#かい":
                    return ["candidates": [["text": "第#1回", "kind": "numeric", "from": "dict"]]]
                default:
                    return [:]
                }
            case "complete":
                return ["entries": [["word": "こうえん", "candidates": [["text": "公園", "kind": "word", "from": "dict"]]],
                                    ["word": "こうえんかい", "candidates": [["text": "講演会", "kind": "word", "from": "dict"]]]]]
            case "reverse":
                return ["entries": [["type": "nasi", "word": "こうえん", "candidates": [["text": "講演", "kind": "word", "from": "user"]]]]]
            default:
                return [:]
            }
        }
        let path = server.path
        EGDPDict.testInstance = EGDPDict(connection: EGDPDict.Connection(path: { path }))
        await MainActor.run {
            Global.skkservDict = nil
            EGDPDict.textInput = nil
        }
    }

    override func tearDown() {
        EGDPDict.testInstance = nil
        server.stop()
    }

    @MainActor private func makeUserDict(privateMode: Bool = false, ignoreUserDictInPrivateMode: Bool = false) throws -> UserDict {
        try UserDict(dicts: [ReadonlyMemoryDict(entries: ["こうえん": [Word("公園"), Word("後援")]], saveToUserDict: true)],
                     userDictEntries: ["こうえん": [Word("公演")]],
                     privateMode: CurrentValueSubject<Bool, Never>(privateMode),
                     ignoreUserDictInPrivateMode: CurrentValueSubject<Bool, Never>(ignoreUserDictInPrivateMode),
                     dateYomis: [],
                     dateConversions: [])
    }

    func testType() {
        XCTAssertEqual(EGDPDict.type(of: "きk"), "ari")
        XCTAssertEqual(EGDPDict.type(of: "こうえん"), "nasi")
        XCTAssertEqual(EGDPDict.type(of: "abbrev"), "nasi")
        XCTAssertEqual(EGDPDict.type(of: "k"), "nasi")
    }

    @MainActor func testReferDicts() throws {
        let userDict = try makeUserDict()
        let textInput = MockTextInput(text: "教授の。")
        textInput.moveCaret(to: 3)
        textInput.setMarkedText("▽こうえん", selectionRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        EGDPDict.textInput = textInput
        // neoskkd の並び (ローカルのユーザー辞書は引かない) → ファイル辞書。Lispは除く
        XCTAssertEqual(userDict.referDicts("こうえん").map(\.word), ["講演", "公園", "後援"])
        XCTAssertEqual(userDict.referDicts("こうえん").first?.annotations.first?.text, "lecture")
        let lookup = server.requests.last!
        XCTAssertEqual(lookup["op"] as? String, "lookup")
        XCTAssertEqual(lookup["type"] as? String, "nasi")
        XCTAssertEqual(lookup["client"] as? String, "amacskk")
        XCTAssertEqual(lookup["before"] as? String, "教授の")
        XCTAssertEqual(lookup["after"] as? String, "。")
        XCTAssertNil(lookup["no_user"])
        // 送りあり
        XCTAssertEqual(userDict.referDicts("きk", option: .okuri("く")).map(\.word), ["効", "聞"])
        XCTAssertEqual(server.requests.last!["type"] as? String, "ari")
        XCTAssertEqual(server.requests.last!["okuri"] as? String, "く")
        // 数値変換は "#" の見出しでも引く
        XCTAssertEqual(userDict.referDicts("1かい").map(\.word), ["第１回"])
    }

    @MainActor func testAddAndDelete() throws {
        let userDict = try makeUserDict()
        userDict.add(yomi: "こうえん", word: Word("講演"), source: .conversion)
        userDict.add(yomi: "きk", word: Word("効", okuri: "く"), source: .conversion)
        userDict.add(yomi: "ねおすっく", word: Word("neoskkd", annotation: Annotation(dictId: "", text: "辞書サーバー")), source: .registering)
        userDict.add(yomi: "#かい", word: Word("第#1回"), source: .conversion)
        let requests = server.requests
        XCTAssertEqual(requests.map { $0["op"] as? String }, ["learn", "learn", "register", "learn"])
        XCTAssertEqual(requests[1]["type"] as? String, "ari")
        XCTAssertEqual(requests[1]["okuri"] as? String, "く")
        XCTAssertEqual((requests[2]["candidate"] as? [String: Any])?["annotation"] as? String, "辞書サーバー")
        XCTAssertEqual((requests[3]["candidate"] as? [String: Any])?["kind"] as? String, "numeric")
        // 単語登録だけが「直近の辞書登録を取り消す」に並ぶ
        XCTAssertEqual(userDict.recentRegisteredCandidates.map(\.yomi), ["ねおすっく"])
        // ローカルのユーザー辞書は変えない
        XCTAssertEqual(userDict.refer("こうえん").map(\.word), ["公演"])

        // 取り消すと purge を送り、一覧から消える
        let entry = userDict.recentRegisteredCandidates[0]
        XCTAssertTrue(userDict.delete(yomi: entry.yomi, word: entry.word))
        XCTAssertEqual(server.requests.last!["op"] as? String, "purge")
        XCTAssertEqual((server.requests.last!["candidate"] as? [String: Any])?["text"] as? String, "neoskkd")
        XCTAssertTrue(userDict.recentRegisteredCandidates.isEmpty)
    }

    @MainActor func testPrivateMode() throws {
        let userDict = try makeUserDict(privateMode: true, ignoreUserDictInPrivateMode: true)
        userDict.add(yomi: "こうえん", word: Word("講演"), source: .conversion)
        XCTAssertTrue(userDict.delete(yomi: "こうえん", word: Word("講演")))
        XCTAssertTrue(server.requests.isEmpty, "プライベートモードでは学習も削除も送らない")
        // ユーザー辞書を参照しない設定では no_user で引く
        XCTAssertEqual(userDict.referDicts("こうえん").map(\.word), ["公園", "後援"])
        XCTAssertEqual(server.requests.last!["no_user"] as? Bool, true)
        XCTAssertNil(userDict.reverseRefer("講演"))
    }

    @MainActor func testCompletionAndReverse() throws {
        let userDict = try makeUserDict()
        XCTAssertEqual(userDict.snapshot().findCompletionsDicts(prefix: "こうえ", findFromAllDicts: false), ["こうえん", "こうえんかい"])
        XCTAssertEqual(server.requests.last!["prefix"] as? String, "こうえ")
        XCTAssertEqual(userDict.reverseRefer("講演"), "こうえん")
        XCTAssertEqual((server.requests.last!["candidate"] as? [String: Any])?["text"] as? String, "講演")
    }

    func testNotRunning() {
        server.stop()
        let dict = EGDPDict(connection: EGDPDict.Connection(path: { "/nonexistent/neoskkd.sock" }))
        XCTAssertEqual(dict.session(context: nil, noUser: false).refer("こうえん", option: nil), [])
        XCTAssertFalse(dict.send(.learn, yomi: "こうえん", word: Word("講演")))
    }
}

@MainActor final class AmacSKKReleaseTests: XCTestCase {
    let v = { (s: String) in try! ReleaseVersion(string: s) }
    let url = URL(string: "https://example.com/")!

    func testState() {
        let installed = (version: v("2.23.1"), build: 3)
        let fork = AmacSKKRelease.ForkRelease(version: v("2.23.1"), build: 3, url: url)
        let ok = AmacSKKRelease.Run(status: "completed", conclusion: "success", url: url)
        XCTAssertEqual(AmacSKKRelease.state(installed: installed, upstream: v("2.23.1"), fork: fork, run: ok), .upToDate(v("2.23.1")))
        XCTAssertEqual(AmacSKKRelease.state(installed: installed, upstream: v("2.24.0"), fork: fork, run: ok), .waiting(upstream: v("2.24.0")))
        let newer = AmacSKKRelease.ForkRelease(version: v("2.24.0"), build: 4, url: url)
        XCTAssertEqual(AmacSKKRelease.state(installed: installed, upstream: v("2.24.0"), fork: newer, run: ok),
                       .available(version: v("2.24.0"), build: 4, url: url))
        // 手元のビルド (ビルド番号 0) には同じバージョンのリリースも新しい
        XCTAssertEqual(AmacSKKRelease.state(installed: (v("2.23.1"), 0), upstream: v("2.23.1"), fork: fork, run: ok),
                       .available(version: v("2.23.1"), build: 3, url: url))
        let failed = AmacSKKRelease.Run(status: "completed", conclusion: "failure", url: url)
        XCTAssertEqual(AmacSKKRelease.state(installed: installed, upstream: v("2.24.0"), fork: fork, run: failed), .failed(url))
        let running = AmacSKKRelease.Run(status: "in_progress", conclusion: nil, url: url)
        XCTAssertEqual(AmacSKKRelease.state(installed: installed, upstream: v("2.24.0"), fork: fork, run: running), .running(url))
        // リリースがまだ無い
        XCTAssertEqual(AmacSKKRelease.state(installed: installed, upstream: v("2.23.1"), fork: nil, run: nil), .upToDate(v("2.23.1")))
    }

    func testParseTag() {
        XCTAssertEqual(AmacSKKRelease.parseTag("amacSKK-2.23.1-12", url: url),
                       AmacSKKRelease.ForkRelease(version: v("2.23.1"), build: 12, url: url))
        XCTAssertNil(AmacSKKRelease.parseTag("2.23.1", url: url))
        XCTAssertNil(AmacSKKRelease.parseTag("stable", url: url))
    }
}
