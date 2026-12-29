////////////////////////////////////////////////////////////////////////////////
//
// MoshTerm — Blink Shell フォークへの追加コード（GPL-3.0）
//
// This file is part of a fork of Blink.
//
// Blink is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Blink is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Blink. If not, see <http://www.gnu.org/licenses/>.
//
////////////////////////////////////////////////////////////////////////////////

import BlinkConfig
import Citadel
import Crypto
import Foundation
import NIOCore

/// 接続時の tmux セッションピッカー（S17）のためのサーバー側セッション一覧取得。
///
/// 既存 SSH/Mosh（libssh）の本接続とは別に、Citadel で一瞬だけ制御用接続を張り
/// `tmux ls` を実行して一覧を得る（SFTP と同じ思想・退行リスクなし）。鍵・ホスト鍵・
/// BKHosts 解決は SFTP（MTSFTPClient）と同じ経路。

/// tmux セッション 1 件
struct MTTmuxSessionInfo: Identifiable, Hashable, Sendable {
  var id: String { name }
  let name: String
  let windows: Int
  /// つないでいる端末（クライアント）の数。このアプリ自身のタブも数に入る
  var attached: Int = 0
  /// 最後に動きがあった時刻。取れなかったら nil
  var lastActivity: Date? = nil
}

/// 一覧取得の結果。
///
/// 以前は失敗も `[]` で返していたため、遅い回線や到達しないホストで
/// 「既存の tmux セッションはありません」と表示され、**サーバーに既存セッションが
/// あるのに新規作成へ誘導**してしまっていた（元の画面に戻れない）。
/// 「本当に無い」と「取れなかった」を型で区別する。
enum MTTmuxListResult: Sendable {
  case sessions([MTTmuxSessionInfo])
  /// hostKeyMismatch: ホスト鍵の不一致で拒否した（UI は「鍵を忘れて再試行」導線を出す）
  case failed(reason: String, hostKeyMismatch: Bool)
}

/// 一覧取得が時間内に終わらなかった
struct MTTmuxListTimeout: LocalizedError {
  var errorDescription: String? { "時間内に応答がありませんでした。" }
}

/// 接続の共有エラー（鍵未対応・認証なし・ホスト不明）
enum MTSSHError: LocalizedError {
  case hostNotFound
  case noAuth(String)
  case unsupportedKey(String)

  var errorDescription: String? {
    switch self {
    case .hostNotFound: return "接続先が見つかりません。"
    case .noAuth(let m): return "認証情報がありません：\(m)"
    case .unsupportedKey(let t): return "未対応の鍵形式です（\(t)）。ed25519 か RSA を使ってください。"
    }
  }
}

/// 競走する 2 つの処理のうち、先に決まった方だけが継続を再開するための入れ物。
/// 継続の二重再開はクラッシュになるため、ロックで 1 度きりを保証する。
private final class MTFirstWinsBox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var cont: CheckedContinuation<T, Error>?

  func install(_ continuation: CheckedContinuation<T, Error>) {
    lock.lock()
    cont = continuation
    lock.unlock()
  }

  /// 先に呼んだ側だけが `true` を返す（2 回目以降は何もしない）
  @discardableResult
  func finish(_ result: Result<T, Error>) -> Bool {
    lock.lock()
    guard let continuation = cont else {
      lock.unlock()
      return false
    }
    cont = nil
    lock.unlock()
    continuation.resume(with: result)
    return true
  }
}

/// サーバーの tmux セッション一覧を取得する（制御用の使い捨て Citadel 接続）。
actor MTTmuxLister {
  let alias: String

  init(alias: String) { self.alias = alias }

  /// 一覧取得の既定のタイムアウト（秒）。遅い回線でシートが固まらないための上限。
  static let defaultTimeout: Double = 8

  /// `tmux ls` を実行してセッション一覧を返す。
  ///
  /// 接続・実行に失敗した場合や、`timeout` 秒以内に終わらなかった場合は
  /// `.failed(reason:)` を返す。セッションが 1 つも無い（tmux 未起動など）ときだけ
  /// `.sessions([])` になる。呼び出し側はこの 2 つを区別して表示すること。
  func list(timeout: Double = MTTmuxLister.defaultTimeout) async -> MTTmuxListResult {
    let alias = self.alias
    do {
      let sessions = try await Self.withTimeout(timeout) {
        try await Self.fetch(alias: alias)
      }
      return .sessions(sessions)
    } catch {
      return .failed(reason: error.localizedDescription,
                     hostKeyMismatch: MTTofuHostKeyValidator.isHostKeyChanged(error))
    }
  }

  /// 実際の取得処理（接続 → `tmux ls` → パース）
  private static func fetch(alias: String) async throws -> [MTTmuxSessionInfo] {
    let client = try await connectClient(alias: alias)
    defer { Task { try? await client.close() } }
    // タイムアウト（withTimeout の cancelAll）が接続中に発生していたら、
    // 張れてしまった接続をすぐ畳んで終わる（コマンドを実行しない）
    try Task.checkCancellation()
    // セッションが 1 つも無いと tmux ls は終了コード 1 を返し、Citadel が throw して
    // 「取れなかった」扱いになってしまう。`|| true` で 0 に正規化し、空の出力＝0 件として
    // 扱う（MTTmuxKiller も同じ理由で終了コードを揃えている）
    let cmd = "tmux ls -F '\(listFormat)' 2>/dev/null || true"
    let buffer = try await client.executeCommand(cmd)
    let text = buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes) ?? ""
    return parseList(text)
  }

  /// `tmux ls -F` に渡すフォーマット（`#{...}` は tmux の書式）。
  /// 名前・ウィンドウ数・つないでいる端末の数・最後に動いた時刻（UNIX 秒）を `:` で区切る。
  ///
  /// 区切りにタブなどの制御文字を使ってはいけない。tmux は UTF-8 でないクライアント
  /// （SSH の非対話実行はロケールが無いのでこれに当たる）へは制御文字を `_` に置き換えて
  /// 出力する。以前はタブ区切りだったため `main-3<TAB>1` が `main-3_1` で届き、分割できずに
  /// 1 行まるごとを名前として扱っていた。一覧には実在しない「実名_ウィンドウ数」が並び、
  /// 選ぶと `tmux new -A -s main-3_1` で別のセッションを新しく作っていた（既存のセッションに
  /// 戻れない・削除も実物に当たらない）。`:` は tmux がセッション名に使わせない文字
  /// （名前に入れると `_` に置き換えられる）なので、名前と衝突しない。
  static let listFormat =
    "#{session_name}:#{session_windows}:#{session_attached}:#{session_activity}"

  /// `tmux ls -F listFormat` の出力を読む。並びは最後に動いた時刻の新しい順
  /// （時刻が取れないものは後ろ、同じなら元の順）。
  static func parseList(_ text: String) -> [MTTmuxSessionInfo] {
    var result: [MTTmuxSessionInfo] = []
    for line in text.split(whereSeparator: \.isNewline) {
      // 名前に `:` は入らないので、先頭の項目が名前。後ろの項目は欠けていてもよい
      let cols = line.split(separator: ":", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) }
      guard let name = cols.first, !name.isEmpty else { continue }
      func int(_ i: Int) -> Int? { cols.count > i ? Int(cols[i]) : nil }
      result.append(MTTmuxSessionInfo(
        name: name,
        windows: int(1) ?? 1,
        attached: int(2) ?? 0,
        lastActivity: int(3).flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }))
    }
    // sorted は安定ではないので、元の位置を添えて順序を決める
    return result.enumerated().sorted { a, b in
      let ta = a.element.lastActivity ?? .distantPast
      let tb = b.element.lastActivity ?? .distantPast
      return ta != tb ? ta > tb : a.offset < b.offset
    }.map(\.element)
  }

  /// 処理とタイマーを競走させ、先に終わった方を採る。
  ///
  /// タスクグループは使えない。`withThrowingTaskGroup` は本体を抜けるときに
  /// 残りの子タスクの完了を待つ仕様のため、Citadel の接続のようにキャンセルへ
  /// 応じない処理があると `cancelAll()` を呼んでも `seconds` では返らず、
  /// OS の TCP タイムアウト（60〜75 秒）まで呼び出し側が固まる。
  /// 非構造化 Task を 2 本競走させ、先に決まった方だけが継続を再開する。
  /// （履歴の取得 `MTTmuxHistory` も同じ使い捨て接続なので、これを使う）
  static func withTimeout<T: Sendable>(
    _ seconds: Double,
    operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    let box = MTFirstWinsBox<T>()
    return try await withCheckedThrowingContinuation { cont in
      box.install(cont)
      let work = Task {
        do { box.finish(.success(try await operation())) }
        catch { box.finish(.failure(error)) }
      }
      Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        // 時間切れ側が勝ったときだけ、取り残した処理にキャンセルを伝える。
        // 応じるかどうかに関わらず、待っている側はここで解放される
        if box.finish(.failure(MTTmuxListTimeout())) {
          work.cancel()
        }
      }
    }
  }

  /// BKHosts の設定で Citadel の SSHClient を確立する（SFTP と同じ鍵/ホスト鍵解決）。
  static func connectClient(alias: String) async throws -> SSHClient {
    // ホスト設定（BKHosts / BKPubKey）はメインスレッドで読む。どちらも静的な配列を
    // ロックなしで列挙するので、ここ（actor・バックグラウンド）で読んでいる最中に
    // メインでホストを追加・削除されると「列挙中に変更された」例外で落ちる
    let (hostName, port, auth): (String, Int, SSHAuthenticationMethod) = try await MainActor.run {
      guard let host = BKHosts.withHost(alias) else { throw MTSSHError.hostNotFound }
      let user = (host.user?.isEmpty == false ? host.user : nil) ?? NSUserName()
      return (host.hostName ?? alias, host.port?.intValue ?? 22,
              try authMethod(for: host, user: user))
    }
    // ホスト鍵は SFTP と同じ検証（known_hosts 照合つき TOFU。MTSFTPClient.swift で定義）
    MTTofuHostKeyValidator.beginAttempt()
    let validator = SSHHostKeyValidator.custom(
      MTTofuHostKeyValidator(hostID: alias, hostName: hostName, port: port))
    return try await SSHClient.connect(
      host: hostName, port: port,
      authenticationMethod: auth, hostKeyValidator: validator, reconnect: .never)
  }

  /// BKHosts から Citadel の認証方式を組み立てる（鍵優先、無ければパスワード）。
  /// ※ MTSFTPSession.authMethod と同等（将来一本化）。ecdsa 等は v1 未対応。
  static func authMethod(for host: BKHosts, user: String) throws -> SSHAuthenticationMethod {
    if let keyName = host.key, !keyName.isEmpty,
       let pubkey = BKPubKey.withID(keyName),
       let priv = pubkey.loadPrivateKey(), !priv.isEmpty {
      let type = (try? SSHKeyDetection.detectPrivateKeyType(from: priv))?.rawValue ?? ""
      switch type {
      case "ssh-ed25519":
        return .ed25519(username: user, privateKey: try Curve25519.Signing.PrivateKey(sshEd25519: priv))
      case "ssh-rsa":
        return .rsa(username: user, privateKey: try Insecure.RSA.PrivateKey(sshRsa: priv))
      default:
        throw MTSSHError.unsupportedKey(type.isEmpty ? "不明" : type)
      }
    }
    if let password = host.password, !password.isEmpty {
      return .passwordBased(username: user, password: password)
    }
    throw MTSSHError.noAuth("鍵もパスワードも設定されていません")
  }
}
