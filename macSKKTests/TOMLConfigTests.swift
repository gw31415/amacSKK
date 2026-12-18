// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest

@testable import macSKK

final class TOMLConfigTests: XCTestCase {
    func testSettings() throws {
        let table = try TOML.parse("""
            # macSKK
            selectedInputSource = "com.apple.keylayout.Dvorak" # 配列
            selectCandidateKeys = "AOEUIDHTN"
            completionConfirmationTimeLimit = 86_400_000
            findCompletionFromAllDicts = false
            directModeBundleIdentifiers = [
              "com.neovide.neovide",
              "com.mitchellh.ghostty", # 末尾のカンマ
            ]
            dictionaries = []
            egdpEnabled = true

            [skkserv]
            enabled = true
            address = "127.0.0.1"
            port = 1178

            [[dateConversions.conversions]]
            calendar = "gregorian"
            format = "yyyy-MM-dd"

            [[dateConversions.conversions]]
            format = 'yyyy年M月d日'
            """)
        XCTAssertEqual(table["selectedInputSource"] as? String, "com.apple.keylayout.Dvorak")
        XCTAssertEqual(table["completionConfirmationTimeLimit"] as? Int, 86400000)
        XCTAssertEqual(table["findCompletionFromAllDicts"] as? Bool, false)
        XCTAssertEqual(table["egdpEnabled"] as? Bool, true)
        XCTAssertEqual(table["directModeBundleIdentifiers"] as? [String], ["com.neovide.neovide", "com.mitchellh.ghostty"])
        XCTAssertEqual((table["dictionaries"] as? [Any])?.count, 0)
        let skkserv = try XCTUnwrap(table["skkserv"] as? [String: Any])
        XCTAssertEqual(skkserv["port"] as? Int, 1178)
        XCTAssertEqual(skkserv["address"] as? String, "127.0.0.1")
        let conversions = try XCTUnwrap((table["dateConversions"] as? [String: Any])?["conversions"] as? [[String: Any]])
        XCTAssertEqual(conversions.map { $0["format"] as? String }, ["yyyy-MM-dd", "yyyy年M月d日"])
        // UserDefaults に入れられる
        XCTAssertTrue(PropertyListSerialization.propertyList(table, isValidFor: .binary))
    }

    func testValues() throws {
        let table = try TOML.parse(#"""
            "quoted key" = "a\tb\u3042\"c\\"
            a.b.c = 1
            hex = 0xff
            neg = -3
            pi = 3.14
            exp = 1e3
            inline = { x = 1, y = [1, 2] }
            date = 1979-05-27T07:32:00Z
            date2 = 1979-05-27 07:32:00+09:00
            local = 1979-05-27
            multi = """
            1行目\
              続き
            2行目"""
            literal = '''
            C:\path'''
            nested = [[1, 2], ["a"]]
            """#)
        XCTAssertEqual(table["quoted key"] as? String, "a\tbあ\"c\\")
        XCTAssertEqual(((table["a"] as? [String: Any])?["b"] as? [String: Any])?["c"] as? Int, 1)
        XCTAssertEqual(table["hex"] as? Int, 255)
        XCTAssertEqual(table["neg"] as? Int, -3)
        XCTAssertEqual(table["pi"] as? Double, 3.14)
        XCTAssertEqual(table["exp"] as? Double, 1000)
        XCTAssertEqual((table["inline"] as? [String: Any])?["y"] as? [Int], [1, 2])
        XCTAssertEqual((table["date"] as? Date)?.timeIntervalSince1970, 296638320)
        XCTAssertEqual((table["date2"] as? Date)?.timeIntervalSince1970, 296638320 - 9 * 3600)
        XCTAssertEqual(table["local"] as? String, "1979-05-27")
        XCTAssertEqual(table["multi"] as? String, "1行目続き\n2行目")
        XCTAssertEqual(table["literal"] as? String, "C:\\path")
        XCTAssertEqual((table["nested"] as? [Any])?.count, 2)
    }

    func testUserDefaultsValues() throws {
        let table = try TOML.parse("""
            selectCandidateKeys = "AOEUIDHTN"
            dictionaries = []
            egdpEnabled = true
            [skkserv]
            enabled = true
            [neoskkd]
            socket = "~/run/neoskkd.sock"
            unknown = 1
            """)
        let (values, ignored) = TOMLConfig.userDefaultsValues(from: table)
        XCTAssertEqual(values["selectCandidateKeys"] as? String, "AOEUIDHTN")
        XCTAssertEqual(values[EGDPDict.socketPathKey] as? String, TOMLConfig.homeDirectory + "/run/neoskkd.sock")
        XCTAssertEqual(Set(values.keys), ["selectCandidateKeys", EGDPDict.socketPathKey])
        XCTAssertEqual(Set(ignored), ["dictionaries", "egdpEnabled", "skkserv", "neoskkd.unknown"])
    }

    func testErrors() {
        for text in [
            "a = ",
            "a = 1\na = 2",
            "[t]\n[t]",
            "a = \"unterminated",
            "a = 1 b = 2",
            "a = [1 2]",
            "a = { x = 1 }\n[a]\ny = 2",
            "a = 012",
            "a = nope",
        ] {
            XCTAssertThrowsError(try TOML.parse(text), text)
        }
    }

    func testErrorLine() {
        XCTAssertThrowsError(try TOML.parse("a = 1\n\nb = ")) { error in
            XCTAssertEqual((error as? TOML.ParseError)?.line, 3)
        }
    }
}
