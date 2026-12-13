// 64_MoshTerm カスタム: 接続先パスワード（キーチェーン）の後始末のテスト
// 対象: Blink/Custom/Hosts/MTHostPasswordStore.swift

import XCTest
@testable import Blink

/// メモリ上のキーチェーン（`sh.blink.pwd` 1 サービス分）
private final class FakeKeychain: MTPasswordKeychain {
  var items: [String: String]
  var failsToList = false

  init(_ items: [String: String] = [:]) { self.items = items }

  func allKeys() -> [String]? { failsToList ? nil : Array(items.keys) }
  func removeItem(forKey key: String) { items[key] = nil }
  func set(_ value: String, forKey key: String) { items[key] = value }
}

/// BKHosts.saveHost と同じ規則で参照キーを付けた接続先
private func host(_ alias: String, hasPassword: Bool = true) -> BKHosts {
  let h = BKHosts()
  h.host = alias
  h.passwordRef = hasPassword ? alias + ".pwd" : ""
  return h
}

final class MTHostPasswordStoreTests: XCTestCase {

  // MARK: - 判定

  func testReferencedKeysIgnoresEmptyRefsAndIncludesConflictCopies() {
    let a = host("a")
    let b = host("b", hasPassword: false)
    let conflict = host("c")
    a.iCloudConflictCopy = conflict
    XCTAssertEqual(MTHostPasswordStore.referencedKeys([a, b]), ["a.pwd", "c.pwd"])
  }

  func testOrphanKeysOnlyPicksUnreferencedPasswordKeys() {
    let orphans = MTHostPasswordStore.orphanKeys(
      keychainKeys: ["a.pwd", "b.pwd", "gone.pwd", "not-a-password"],
      referenced: ["a.pwd", "b.pwd"]
    )
    XCTAssertEqual(orphans, ["gone.pwd"])
  }

  func testDeleteKeepsKeysStillReferencedByRemainingHosts() {
    let deleted = host("a")
    // 残っている接続先が、たまたま同じキーを参照している（iCloud の競合コピーなど）
    let remaining = host("b")
    remaining.passwordRef = "a.pwd"
    XCTAssertEqual(MTHostPasswordStore.keysToRemove(ofDeleted: [deleted], remaining: [remaining]), [])
    XCTAssertEqual(MTHostPasswordStore.keysToRemove(ofDeleted: [deleted], remaining: [host("b")]), ["a.pwd"])
  }

  func testDeleteRemovesAliasKeyEvenWhenHostHadNoPasswordRef() {
    // パスワード無しで保存し直した接続先でも、以前の `<別名>.pwd` が残っていれば消す
    XCTAssertEqual(MTHostPasswordStore.keysToRemove(ofDeleted: [host("a", hasPassword: false)], remaining: []), ["a.pwd"])
  }

  func testSaveRemovesOldAliasKeyAfterRename() {
    let renamed = host("new")
    let keys = MTHostPasswordStore.keysToRemove(
      afterSaving: renamed, savedPassword: "secret", previousAlias: "old", allHosts: [renamed, host("other")]
    )
    XCTAssertEqual(keys, ["old.pwd"])
  }

  func testSaveWithoutRenameOrEmptyPasswordRemovesNothing() {
    let h = host("a")
    XCTAssertEqual(MTHostPasswordStore.keysToRemove(afterSaving: h, savedPassword: "secret", previousAlias: "a", allHosts: [h]), [])
    XCTAssertEqual(MTHostPasswordStore.keysToRemove(afterSaving: h, savedPassword: "secret", previousAlias: nil, allHosts: [h]), [])
  }

  func testSaveRemovesItemForEmptyPassword() {
    let h = host("a")
    XCTAssertEqual(MTHostPasswordStore.keysToRemove(afterSaving: h, savedPassword: "", previousAlias: "a", allHosts: [h]), ["a.pwd"])
  }

  func testSaveKeepsOldAliasKeyWhenAnotherHostUsesIt() {
    let renamed = host("new")
    let other = host("x")
    other.passwordRef = "old.pwd"
    XCTAssertEqual(
      MTHostPasswordStore.keysToRemove(afterSaving: renamed, savedPassword: "secret", previousAlias: "old", allHosts: [renamed, other]),
      []
    )
  }

  // MARK: - 起動時の掃除

  func testStartupCleanupSkipsWhenHostsFileCouldNotBeRead() {
    let keychain = FakeKeychain(["a.pwd": "pa", "b.pwd": "pb"])
    XCTAssertNil(MTHostPasswordStore.removeOrphans(fileHosts: nil, liveHosts: [], keychain: keychain))
    XCTAssertEqual(keychain.items.count, 2)
  }

  func testStartupCleanupDoesNothingWhenKeychainCannotBeListed() {
    let keychain = FakeKeychain(["a.pwd": "pa"])
    keychain.failsToList = true
    XCTAssertEqual(MTHostPasswordStore.removeOrphans(fileHosts: [], liveHosts: [], keychain: keychain), [])
    XCTAssertEqual(keychain.items, ["a.pwd": "pa"])
  }

  func testStartupCleanupRemovesOnlyUnreferencedItems() {
    let keychain = FakeKeychain(["a.pwd": "pa", "gone.pwd": "old", "mem.pwd": "pm"])
    // mem はメモリ上にだけある（ファイル保存前）接続先
    let removed = MTHostPasswordStore.removeOrphans(fileHosts: [host("a")], liveHosts: [host("mem")], keychain: keychain)
    XCTAssertEqual(removed, ["gone.pwd"])
    XCTAssertEqual(keychain.items, ["a.pwd": "pa", "mem.pwd": "pm"])
  }

  func testStartupCleanupWithEmptyHostsFileRemovesEverything() {
    // ファイルは読めて、接続先が 0 件（全部消した）なら、残りはすべて不要
    let keychain = FakeKeychain(["a.pwd": "pa"])
    XCTAssertEqual(MTHostPasswordStore.removeOrphans(fileHosts: [], liveHosts: [], keychain: keychain), ["a.pwd"])
    XCTAssertTrue(keychain.items.isEmpty)
  }

  // MARK: - 削除 → 再作成 → 再起動

  /// 削除した接続先と同じ別名で作り直しても、古いパスワードが使われず、
  /// 残した接続先のパスワードは消えない。
  func testDeleteRecreateRestart() {
    let keychain = FakeKeychain(["a.pwd": "old-secret", "b.pwd": "b-secret"])
    let a = host("a")
    let b = host("b")

    // 削除（Iroha の接続先シート / 設定 › 接続先 のどちらも didDelete を呼ぶ）
    MTHostPasswordStore.removeKeys(ofDeleted: [a], remaining: [b], keychain: keychain)
    XCTAssertNil(keychain.items["a.pwd"])
    XCTAssertEqual(keychain.items["b.pwd"], "b-secret")

    // 同じ別名で、パスワード欄を空にして作り直す（saveHost は空文字を書く）
    let recreated = host("a")
    keychain.set("", forKey: "a.pwd")
    MTHostPasswordStore.removeKeys(
      afterSaving: recreated, savedPassword: "", previousAlias: nil, allHosts: [b, recreated], keychain: keychain
    )
    XCTAssertNil(keychain.items["a.pwd"], "古いパスワードも空文字も残さない")

    // 再起動（接続先ファイルを読めた状態で掃除）
    let removed = MTHostPasswordStore.removeOrphans(fileHosts: [b, recreated], liveHosts: [b, recreated], keychain: keychain)
    XCTAssertEqual(removed, [])
    XCTAssertEqual(keychain.items, ["b.pwd": "b-secret"])
  }

  /// この変更より前に削除され、キーチェーンに残った項目は、再作成後の再起動で消える。
  /// 再作成した接続先がパスワード無し（参照キー空）なら、古いパスワードは使われない。
  func testLeftoverFromOldDeletionIsRemovedOnRestart() {
    let keychain = FakeKeychain(["a.pwd": "old-secret", "b.pwd": "b-secret"])
    let recreated = host("a", hasPassword: false)
    let b = host("b")
    XCTAssertEqual(
      MTHostPasswordStore.removeOrphans(fileHosts: [recreated, b], liveHosts: [recreated, b], keychain: keychain),
      ["a.pwd"]
    )
    XCTAssertEqual(keychain.items, ["b.pwd": "b-secret"])
  }

  // MARK: - 実際のキーチェーン（本番のサービス名は使わない）

  func testRealKeychainCleanupKeepsReferencedAndRemovesOrphans() throws {
    let service = "sh.blink.pwd.test-" + UUID().uuidString
    let store = UICKeyChainStore(service: service)
    defer { store.removeAllItems() }
    guard store.setString("keep-secret", forKey: "keep.pwd"),
          store.setString("old-secret", forKey: "gone.pwd")
    else {
      throw XCTSkip("このテスト環境ではキーチェーンに書き込めない")
    }

    let keychain = MTUICKeyChainPasswords(service: service)
    XCTAssertEqual(Set(keychain.allKeys() ?? []), ["keep.pwd", "gone.pwd"])

    let removed = MTHostPasswordStore.removeOrphans(fileHosts: [host("keep")], liveHosts: [], keychain: keychain)
    XCTAssertEqual(removed, ["gone.pwd"])
    XCTAssertEqual(store.string(forKey: "keep.pwd"), "keep-secret")
    XCTAssertNil(store.string(forKey: "gone.pwd"))

    MTHostPasswordStore.removeKeys(ofDeleted: [host("keep")], remaining: [], keychain: keychain)
    XCTAssertNil(store.string(forKey: "keep.pwd"))
  }

  // MARK: - 接続先ファイル

  func testLoadHostsFileReturnsNilForMissingOrBrokenFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    XCTAssertNil(MTHostPasswordStore.loadHostsFile(path: dir.appendingPathComponent("missing").path))

    let broken = dir.appendingPathComponent("broken")
    try Data("not an archive".utf8).write(to: broken)
    XCTAssertNil(MTHostPasswordStore.loadHostsFile(path: broken.path))
  }

  func testLoadHostsFileReadsArchivedHosts() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let data = try NSKeyedArchiver.archivedData(withRootObject: [host("a"), host("b", hasPassword: false)], requiringSecureCoding: true)
    try data.write(to: file)

    let hosts = try XCTUnwrap(MTHostPasswordStore.loadHostsFile(path: file.path))
    XCTAssertEqual(hosts.map(\.host), ["a", "b"])
    XCTAssertEqual(MTHostPasswordStore.referencedKeys(hosts), ["a.pwd"])
  }

  func testEmptyArchiveIsReadableAsZeroHosts() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let data = try NSKeyedArchiver.archivedData(withRootObject: [BKHosts](), requiringSecureCoding: true)
    try data.write(to: file)
    XCTAssertEqual(MTHostPasswordStore.loadHostsFile(path: file.path)?.count, 0)
  }
}
