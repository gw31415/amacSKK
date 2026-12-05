// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Foundation

/**
 * amacSKK のリリースの状態を確かめる。upstream の更新チェックの代わりに使う。
 *
 * upstream (mtgto/macSKK) の最新リリースは upstream と同じ ``UpdateChecker`` で、
 * フォーク (gw31415/amacSKK) のリリースとリリース用の Actions (release.yml) の結果は GitHub API で引く。
 * フォークのリリースのタグは `amacSKK-<upstream のバージョン>-<ビルド番号>` (Homebrew の cask gw31415/tap/amacskk が同じ版を指す)。
 * ビルド番号は Info.plist の `AmacSKKBuild` に入る (手元でビルドしたものは空)。
 */
@MainActor final class AmacSKKRelease {
    static let shared = AmacSKKRelease()

    nonisolated static let repository = "gw31415/amacSKK"
    nonisolated static let workflowURL = URL(string: "https://github.com/\(repository)/actions/workflows/release.yml")!

    enum State: Equatable {
        /// upstream の最新リリースまで入っている
        case upToDate(ReleaseVersion)
        /// upstream の新しいリリースに amacSKK のリリースが追いついていない (Actions で追従させる)
        case waiting(upstream: ReleaseVersion)
        /// Actions で追従中
        case running(URL)
        /// 入れたものより新しい amacSKK のリリースがある
        case available(version: ReleaseVersion, build: Int, url: URL)
        /// 最後のリリース用の Actions が失敗した
        case failed(URL)
    }

    /// 最後に確かめた状態。まだ確かめていないか、確かめられなかったら nil
    private(set) var state: State?
    private var task: Task<Void, Never>?
    private var lastChecked: Date?

    /// 入れてある amacSKK のバージョンとビルド番号 (手元のビルドは 0)
    nonisolated static var installed: (version: ReleaseVersion, build: Int)? {
        guard let string = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              let version = try? ReleaseVersion(string: string) else { return nil }
        let build = (Bundle.main.infoDictionary?["AmacSKKBuild"] as? String).flatMap { Int($0) } ?? 0
        return (version, build)
    }

    /// 起動時と 6 時間ごとに確かめる
    func start() {
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: .seconds(6 * 60 * 60))
            }
        }
    }

    func check() async {
        lastChecked = Date()
        guard let installed = Self.installed else { return }
        do {
            async let upstream = LatestReleaseFetcher.shared.fetch()
            async let fork = Self.fetchForkRelease()
            async let run = Self.fetchLatestRun()
            let (latest, release, lastRun) = try await (upstream, fork, run)
            state = Self.state(installed: installed, upstream: latest.version, fork: release, run: lastRun)
            logger.log("amacSKK のリリースの状態: \(String(describing: self.state), privacy: .public)")
        } catch {
            logger.error("amacSKK のリリースの状態を確かめられませんでした: \(error)")
        }
    }

    struct ForkRelease: Equatable {
        let version: ReleaseVersion
        let build: Int
        let url: URL
    }

    struct Run: Equatable {
        let status: String
        let conclusion: String?
        let url: URL
    }

    /// 状態を決める。入れられる新しいリリース > Actions の失敗・実行中 > 追従待ち > 最新、の順。
    nonisolated static func state(installed: (version: ReleaseVersion, build: Int), upstream: ReleaseVersion,
                                  fork: ForkRelease?, run: Run?) -> State {
        if let fork, (fork.version, fork.build) > (installed.version, installed.build) {
            return .available(version: fork.version, build: fork.build, url: fork.url)
        }
        if let run {
            if run.status != "completed" {
                return .running(run.url)
            } else if run.conclusion != "success" && run.conclusion != "skipped" && run.conclusion != "cancelled" {
                return .failed(run.url)
            }
        }
        let released = max(fork?.version ?? installed.version, installed.version)
        if upstream > released {
            return .waiting(upstream: upstream)
        }
        return .upToDate(installed.version)
    }

    /// 入力メニューの最後に区切り線のあとで出す項目。最新なら押せない項目、確かめていなければ nil
    func menuItem(action: Selector) -> NSMenuItem? {
        if let lastChecked, -lastChecked.timeIntervalSinceNow > 10 * 60 {
            Task { await check() }
        }
        guard let state else { return nil }
        let title: String
        switch state {
        case .upToDate(let version):
            title = "amacSKK \(version) は最新です"
        case .waiting(let upstream):
            title = "upstream \(upstream) に追従する（Actions を開く）"
        case .running:
            title = "amacSKK のリリースを作成中（Actions を開く）"
        case .available(let version, let build, _):
            title = "amacSKK \(version) (\(build)) が出ています（brew upgrade で入れる）"
        case .failed:
            title = "amacSKK のリリースに失敗しました（ログを開く）"
        }
        // 最新なら押せない項目にする (メニューは自動で有効・無効を決めるので、アクションを付けない)
        if case .upToDate = state { return NSMenuItem(title: title, action: nil, keyEquivalent: "") }
        return NSMenuItem(title: title, action: action, keyEquivalent: "")
    }

    /// 状態に合わせたページを開く
    func open() {
        switch state {
        case .waiting, .upToDate, nil:
            NSWorkspace.shared.open(Self.workflowURL)
        case .running(let url), .failed(let url), .available(_, _, let url):
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - GitHub API

    nonisolated private static func get(_ path: String) async throws -> Any {
        var request = URLRequest(url: URL(string: "https://api.github.com/\(path)")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return NSNull() }
        guard status == 200 else { throw URLError(.badServerResponse) }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// フォークの最新リリース。まだ無ければ nil
    nonisolated static func fetchForkRelease() async throws -> ForkRelease? {
        guard let json = try await get("repos/\(repository)/releases/latest") as? [String: Any],
              let tag = json["tag_name"] as? String,
              let string = json["html_url"] as? String, let url = URL(string: string) else { return nil }
        return parseTag(tag, url: url)
    }

    /// `amacSKK-2.23.1-5` を読む
    nonisolated static func parseTag(_ tag: String, url: URL) -> ForkRelease? {
        guard let match = tag.wholeMatch(of: /amacSKK-([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)/),
              let version = try? ReleaseVersion(string: String(match.1)),
              let build = Int(match.2) else { return nil }
        return ForkRelease(version: version, build: build, url: url)
    }

    /// release.yml の最後の実行。まだ無ければ nil
    nonisolated static func fetchLatestRun() async throws -> Run? {
        guard let json = try await get("repos/\(repository)/actions/workflows/release.yml/runs?per_page=1") as? [String: Any],
              let run = (json["workflow_runs"] as? [[String: Any]])?.first,
              let status = run["status"] as? String,
              let string = run["html_url"] as? String, let url = URL(string: string) else { return nil }
        return Run(status: status, conclusion: run["conclusion"] as? String, url: url)
    }
}
