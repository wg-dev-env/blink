// 64_MoshTerm カスタム: 接続先パスワード（キーチェーン）の後始末
//
// 接続先のパスワードは BKHosts.saveHost がキーチェーン（サービス `sh.blink.pwd`、
// キー `<別名>.pwd`）へ書く。本家は接続先を消しても、別名を変えても、この項目を
// 消さないため、使われないパスワードが端末に残り続ける。ここでは次の 3 つを行う。
//
// 1. 接続先を削除したとき、その項目を消す（Iroha の接続先シート / 設定 › 接続先）
// 2. 保存したとき、別名変更前の `<旧別名>.pwd` と、空のパスワードの項目を消す
// 3. 起動時、どの接続先からも参照されていない項目を消す
//
// どの経路でも「まだ残っている接続先が参照しているキー」は消さない。
// 3 は接続先ファイルを読めたときだけ行う。読み込み前・読み込み失敗時に掃除すると、
// 全項目を未参照と判定して、使っているパスワードまで消してしまうため。
//
// 既存ファイルには呼び出しを 1 行ずつ足すだけにして、判定はここに閉じる。

import Foundation

/// `sh.blink.pwd` の項目を列挙・削除する最小のインターフェイス（テストで差し替える）
protocol MTPasswordKeychain {
  /// サービス内の全キー。取得できなければ nil
  func allKeys() -> [String]?
  func removeItem(forKey key: String)
}

/// 実際のキーチェーン。BKHosts と同じく、サービス名だけを指定して開く
struct MTUICKeyChainPasswords: MTPasswordKeychain {
  let service: String

  func allKeys() -> [String]? {
    UICKeyChainStore(service: service).allKeys as? [String]
  }

  func removeItem(forKey key: String) {
    UICKeyChainStore(service: service).removeItem(forKey: key)
  }
}

@objc final class MTHostPasswordStore: NSObject {
  /// BKHosts.m の `__get_keychain()` と同じサービス名（識別子は変えない）
  static let service = "sh.blink.pwd"
  static let keySuffix = ".pwd"

  static var keychain: MTPasswordKeychain = MTUICKeyChainPasswords(service: service)

  // MARK: - 既存コードからの呼び出し口

  /// 接続先を削除した後に呼ぶ。`BKHosts.all()` から取り除いた後であること。
  @objc static func didDelete(_ hosts: [BKHosts]) {
    let removed = removeKeys(ofDeleted: hosts, remaining: BKHosts.allHosts() ?? [], keychain: keychain)
    log("deleted hosts: removed \(removed.count) item(s)")
  }

  /// 接続先を保存した後に呼ぶ。`previousAlias` は編集前の別名（新規なら nil）。
  @objc static func didSave(_ host: BKHosts, previousAlias: String?) {
    let removed = removeKeys(
      afterSaving: host,
      savedPassword: host.password,
      previousAlias: previousAlias,
      allHosts: BKHosts.allHosts() ?? [],
      keychain: keychain
    )
    if !removed.isEmpty {
      log("saved host: removed \(removed.count) item(s)")
    }
  }

  /// 起動時、接続先の読み込みが済んだ後に呼ぶ。
  @objc static func cleanupOrphans() {
    let fileHosts = loadHostsFile()
    guard let removed = removeOrphans(
      fileHosts: fileHosts,
      liveHosts: fileHosts == nil ? [] : (BKHosts.allHosts() ?? []),
      keychain: keychain
    ) else {
      log("startup cleanup skipped: hosts file is missing or unreadable")
      return
    }
    log("startup cleanup: removed \(removed.count) item(s)")
  }

  // MARK: - 判定（テスト対象）

  /// 接続先が参照しているキーの集合。iCloud の競合コピーの参照も含める
  static func referencedKeys(_ hosts: [BKHosts]) -> Set<String> {
    var refs = Set<String>()
    for host in hosts {
      if let ref = host.passwordRef, !ref.isEmpty { refs.insert(ref) }
      if let ref = host.iCloudConflictCopy?.passwordRef, !ref.isEmpty { refs.insert(ref) }
    }
    return refs
  }

  static func key(forAlias alias: String?) -> String? {
    guard let alias = alias, !alias.isEmpty else { return nil }
    return alias + keySuffix
  }

  /// キーチェーンにあって、どの接続先からも参照されていないキー
  static func orphanKeys(keychainKeys: [String], referenced: Set<String>) -> [String] {
    Set(keychainKeys)
      .filter { $0.hasSuffix(keySuffix) && !referenced.contains($0) }
      .sorted()
  }

  /// 削除した接続先のキーのうち、残っている接続先が参照していないもの
  static func keysToRemove(ofDeleted deleted: [BKHosts], remaining: [BKHosts]) -> [String] {
    var candidates = Set<String>()
    for host in deleted {
      if let ref = host.passwordRef, !ref.isEmpty { candidates.insert(ref) }
      if let key = key(forAlias: host.host) { candidates.insert(key) }
    }
    return candidates.subtracting(referencedKeys(remaining)).sorted()
  }

  /// 保存後に消すキー: 別名変更前の `<旧別名>.pwd` と、空のパスワードの項目。
  /// 保存した接続先以外が参照しているキーは消さない
  static func keysToRemove(
    afterSaving host: BKHosts,
    savedPassword: String?,
    previousAlias: String?,
    allHosts: [BKHosts]
  ) -> [String] {
    var candidates = Set<String>()
    if let oldKey = key(forAlias: previousAlias), previousAlias != host.host,
       oldKey != host.passwordRef {
      candidates.insert(oldKey)
    }
    if savedPassword == "", let ref = host.passwordRef, !ref.isEmpty {
      candidates.insert(ref)
    }
    let others = allHosts.filter { $0 !== host }
    return candidates.subtracting(referencedKeys(others)).sorted()
  }

  // MARK: - 実行（キーチェーンを差し替えてテストする）

  @discardableResult
  static func removeKeys(ofDeleted deleted: [BKHosts], remaining: [BKHosts], keychain: MTPasswordKeychain) -> [String] {
    let keys = keysToRemove(ofDeleted: deleted, remaining: remaining)
    keys.forEach(keychain.removeItem(forKey:))
    return keys
  }

  @discardableResult
  static func removeKeys(
    afterSaving host: BKHosts,
    savedPassword: String?,
    previousAlias: String?,
    allHosts: [BKHosts],
    keychain: MTPasswordKeychain
  ) -> [String] {
    let keys = keysToRemove(afterSaving: host, savedPassword: savedPassword, previousAlias: previousAlias, allHosts: allHosts)
    keys.forEach(keychain.removeItem(forKey:))
    return keys
  }

  /// 起動時の掃除。`fileHosts` が nil（接続先ファイルが無い・読めない）なら何もせず nil を返す。
  /// `liveHosts` はメモリ上の接続先（保存に失敗したものを取りこぼさないために合わせて見る）
  @discardableResult
  static func removeOrphans(fileHosts: [BKHosts]?, liveHosts: [BKHosts], keychain: MTPasswordKeychain) -> [String]? {
    guard let fileHosts = fileHosts else { return nil }
    guard let keys = keychain.allKeys() else { return [] }
    let orphans = orphanKeys(keychainKeys: keys, referenced: referencedKeys(fileHosts + liveHosts))
    orphans.forEach(keychain.removeItem(forKey:))
    return orphans
  }

  // MARK: - 接続先ファイル

  /// 接続先ファイルを BKHosts.loadHosts と同じ方法で読む。
  /// ファイルが無い・読めない・解読できないときは nil（＝掃除しない）
  static func loadHostsFile(path: String = BlinkPaths.blinkHostsFile()) -> [BKHosts]? {
    guard FileManager.default.fileExists(atPath: path),
          let data = try? Data(contentsOf: URL(fileURLWithPath: path))
    else {
      return nil
    }
    return (try? NSKeyedUnarchiver.unarchivedArrayOfObjects(ofClass: BKHosts.self, from: data)) ?? nil
  }

  private static func log(_ message: String) {
    NSLog("[MTHostPasswordStore] %@", message)
  }
}
