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

import PhotosUI
import UIKit

/// 画像を接続先へ送り、そのパスを入力行へ入れる（「画像を送る」）。
///
/// 端末には画像を貼れない。接続先で動いている Claude Code などにスクリーンショットを
/// 見せるには、ファイルとして送ってパスを渡すしかない。SFTP の画面で送ってパスを
/// 手で打つ代わりに、1 回の操作で済ませる。
///
/// 接続は SFTP の画面と同じ使い捨ての Citadel 接続（本接続の Mosh/SSH には触らない）。
enum MTImageUpload {
  /// 送り先（接続先のホームからの相対）。上から順に作る
  static let remoteDirectories = [".iroha", ".iroha/uploads"]

  /// PNG のままで送る上限。超えたら縮めて JPEG にする
  static let pngLimit = 3 * 1024 * 1024
  /// JPEG にするときの長辺の上限（px）
  static let maxLongSide: CGFloat = 2576
  static let jpegQuality: CGFloat = 0.85
  /// 接続から送り終わりまでの上限（秒）
  static let timeout: Double = 30

  enum Failure: LocalizedError {
    case cannotEncode
    case tooManyDuplicates

    var errorDescription: String? {
      switch self {
      case .cannotEncode: return "画像を変換できませんでした。"
      case .tooManyDuplicates: return "同じ名前のファイルが多すぎます。"
      }
    }
  }

  /// 送るデータと拡張子
  struct Payload {
    let data: Data
    let fileExtension: String
  }

  // MARK: - 変換

  /// PNG にして上限以下ならそのまま。超えるなら長辺を縮めて JPEG にする。
  /// スクリーンショットは PNG のまま（文字が潰れない）、写真は JPEG になる
  static func encode(_ image: UIImage, pngLimit: Int = pngLimit) throws -> Payload {
    // PNG のまま送るのは、向きが「上」の画像だけ。`pngData()` は向きの情報を書き出さないので、
    // 向き付きの写真（カメラで撮ったもの）を PNG にすると横倒しで届く。向き付きは下の描き直し
    // （向きを反映する）へ回す。スクリーンショットは向きが「上」なので従来どおり PNG
    if image.imageOrientation == .up, let png = image.pngData(), png.count <= pngLimit {
      return Payload(data: png, fileExtension: "png")
    }
    let target = fittedSize(image.size.applying(.init(scaleX: image.scale, y: image.scale)))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
    guard let jpeg = resized.jpegData(compressionQuality: jpegQuality) else {
      throw Failure.cannotEncode
    }
    return Payload(data: jpeg, fileExtension: "jpg")
  }

  /// 長辺が上限に収まる大きさ（縦横比はそのまま。小さい画像は拡大しない）
  static func fittedSize(_ size: CGSize, maxLongSide: CGFloat = maxLongSide) -> CGSize {
    let long = max(size.width, size.height)
    guard long > maxLongSide, long > 0 else { return size }
    let ratio = maxLongSide / long
    return CGSize(width: (size.width * ratio).rounded(), height: (size.height * ratio).rounded())
  }

  // MARK: - 名前とパス

  /// `img-20261229-101530.png`。`sequence` が 2 以上なら `-2` のように付ける（同じ秒の重なり）
  static func fileName(date: Date, fileExtension: String, sequence: Int = 1,
                       timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let suffix = sequence > 1 ? "-\(sequence)" : ""
    return "img-\(formatter.string(from: date))\(suffix).\(fileExtension)"
  }

  /// ホームと相対パスをつなぐ（ホームが `/` で終わっていても `//` にしない）
  static func join(_ home: String, _ relative: String) -> String {
    home.hasSuffix("/") ? home + relative : home + "/" + relative
  }

  /// 入力行へ入れる形。英数と `/ . _ - ~ + @ :` だけならそのまま、それ以外が混じれば
  /// シングルクォートで囲む（ホームに空白や日本語があるとき、シェルで 1 語にならない）
  static func shellWord(_ path: String) -> String {
    let safe = CharacterSet(charactersIn:
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-~+@:")
    if !path.isEmpty, path.unicodeScalars.allSatisfy({ safe.contains($0) }) { return path }
    return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  // MARK: - 送信

  /// 画像を送り、接続先での絶対パスを返す。
  /// 接続・作成・送信のどこで失敗しても throw する（時間切れも含む）
  static func send(_ payload: Payload, alias: String, date: Date = Date()) async throws -> String {
    // 一時ファイル経由で送る（SFTP の送信は、ファイルを一定の大きさずつ読んで送る作り）
    let local = FileManager.default.temporaryDirectory
      .appendingPathComponent("mt-image-\(UUID().uuidString).\(payload.fileExtension)")
    try payload.data.write(to: local, options: .atomic)
    defer { try? FileManager.default.removeItem(at: local) }

    return try await MTTmuxLister.withTimeout(timeout) {
      let session = MTSFTPSession(alias: alias)
      do {
        try await session.connect()
        try Task.checkCancellation()
        let home = try await session.homeDirectory()
        for dir in remoteDirectories {
          try await session.makeDirectoryIfNeeded(join(home, dir))
        }
        let base = join(home, remoteDirectories[remoteDirectories.count - 1])
        // 送信は既存を上書きするので、同じ秒に重なったら番号を付けて避ける
        var path: String? = nil
        for sequence in 1...20 {
          let candidate = join(base, fileName(date: date, fileExtension: payload.fileExtension,
                                              sequence: sequence))
          if try await !session.exists(candidate) {
            path = candidate
            break
          }
        }
        guard let path else { throw Failure.tooManyDuplicates }
        _ = try await session.upload(from: local, to: path)
        await session.disconnect()
        return path
      } catch {
        await session.disconnect()
        throw error
      }
    }
  }
}

// MARK: - 写真の選択

/// iOS 標準の写真選択（PHPicker）を 1 枚だけ選ぶ形で出す。
/// 選択画面は別プロセスで動くので、写真へのアクセス許可は要らない。
final class MTImagePicker: NSObject, PHPickerViewControllerDelegate {
  enum Outcome {
    case image(UIImage)
    /// 選ばずに閉じた
    case cancelled
    /// 選んだが読み込めなかった
    case failed
  }

  private let completion: (Outcome) -> Void
  private static var keepAliveKey: UInt8 = 0

  private init(completion: @escaping (Outcome) -> Void) {
    self.completion = completion
  }

  /// 選択画面を作って返す（出すのは呼び出し側）。`completion` は画面が閉じたあと、
  /// メインスレッドで呼ぶ
  static func make(completion: @escaping (Outcome) -> Void) -> PHPickerViewController {
    var configuration = PHPickerConfiguration()
    configuration.filter = .images
    configuration.selectionLimit = 1
    let picker = PHPickerViewController(configuration: configuration)
    let delegate = MTImagePicker(completion: completion)
    picker.delegate = delegate
    // delegate は弱参照なので、選択画面が生きている間だけ持たせておく
    objc_setAssociatedObject(picker, &keepAliveKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return picker
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    let completion = self.completion
    // 出した側（SpaceController）の dismiss を通す。そこでシート用の入力ブロックを降ろし、
    // 端末へフォーカスを戻している。picker.dismiss だとそこを通らず、キーボードが戻らない
    (picker.presentingViewController ?? picker).dismiss(animated: true) {
      guard let provider = results.first?.itemProvider else {
        completion(.cancelled)
        return
      }
      guard provider.canLoadObject(ofClass: UIImage.self) else {
        completion(.failed)
        return
      }
      provider.loadObject(ofClass: UIImage.self) { object, _ in
        DispatchQueue.main.async {
          if let image = object as? UIImage { completion(.image(image)) } else { completion(.failed) }
        }
      }
    }
  }
}
