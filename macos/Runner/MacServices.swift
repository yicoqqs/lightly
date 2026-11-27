import AppKit
import AVKit
import FlutterMacOS
import Security
import UniformTypeIdentifiers
import WebKit

@MainActor
final class MacServices {
  struct LoginSite {
    let title: String
    let page: URL
    let cookieURL: URL
    let required: Set<String>
    var requireAll = true

    func session(_ cookies: [HTTPCookie]) -> String? {
      let names = Set(cookies.map(\.name))
      guard requireAll ? required.isSubset(of: names) : !required.isDisjoint(with: names) else { return nil }
      let value = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
      return value.utf8.count <= 16_384 ? value : nil
    }
  }

  static let bilibili = LoginSite(title: "登录 B 站", page: URL(string: "https://passport.bilibili.com/login")!,
    cookieURL: URL(string: "https://api.bilibili.com/")!, required: ["SESSDATA"])
  private static let quark = LoginSite(title: "登录夸克网盘", page: URL(string: "https://pan.quark.cn/?fr=pc&platform=pc")!,
    cookieURL: URL(string: "https://pan.quark.cn/account/info")!, required: ["__pus", "__puus"])
  private static let uc = LoginSite(title: "登录 UC 网盘", page: URL(string: "https://drive.uc.cn/")!,
    cookieURL: URL(string: "https://drive.uc.cn/account/info")!, required: ["__pus", "__puus"])
  private static let douyin = LoginSite(title: "登录抖音", page: URL(string: "https://www.douyin.com/")!,
    cookieURL: URL(string: "https://www.douyin.com/")!, required: ["sessionid", "sessionid_ss"], requireAll: false)

  private weak var window: NSWindow?
  private var login: MacLogin?
  private var resolver: MacDouyin?
  private var players: [UUID: MacVideoWindow] = [:]

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    FlutterMethodChannel(name: "clear_download/linux_files", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in self?.files(call, result) }
    FlutterMethodChannel(name: "clear_download/explorer", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in Self.explorer(call, result) }
    FlutterMethodChannel(name: "clear_download/quark_login", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in self?.session(call, result) }
    FlutterMethodChannel(name: "clear_download/browser_passwords", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in MacBrowserCredentials.handle(call, result) }
    FlutterMethodChannel(name: "clear_download/douyin", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in self?.douyin(call, result) }
  }

  private func files(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    if call.method == "playMedia" {
      let args = call.arguments as? [String: Any] ?? [:]
      guard let source = args["source"] as? String else { result(nil); return }
      let url = source.hasPrefix("/") ? URL(fileURLWithPath: source) : httpURL(source)
      guard let url = url else { result(nil); return }
      let id = UUID()
      let player = MacVideoWindow(url: url, title: args["title"] as? String ?? "视频播放",
        position: args["positionMs"] as? Int ?? 0) { [weak self] position in
          self?.players[id] = nil
          result(position)
        }
      players[id] = player
      player.showWindow(nil)
      return
    }
    guard ["folder", "transferFolder", "transferFiles", "torrent", "subtitle", "localVideo"].contains(call.method) else {
      result(FlutterMethodNotImplemented); return
    }
    guard let window = window else { result(nil); return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = call.method == "folder" || call.method == "transferFolder"
    panel.canChooseFiles = !panel.canChooseDirectories
    panel.allowsMultipleSelection = call.method == "transferFiles"
    if let initial = call.arguments as? String, initial.hasPrefix("/") {
      panel.directoryURL = URL(fileURLWithPath: initial, isDirectory: true)
    }
    let extensions: [String]
    switch call.method {
    case "torrent": extensions = ["torrent"]
    case "subtitle": extensions = ["srt", "ass", "ssa", "vtt"]
    case "localVideo": extensions = ["mp4", "mov", "m4v", "mkv", "webm", "avi"]
    default: extensions = []
    }
    if !extensions.isEmpty { panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) } }
    panel.beginSheetModal(for: window) { response in
      if panel.allowsMultipleSelection {
        result(response == .OK ? panel.urls.map(\.path) : [])
      } else {
        result(response == .OK ? panel.url?.path : nil)
      }
    }
  }

  private static func explorer(_ call: FlutterMethodCall, _ result: FlutterResult) {
    switch call.method {
    case "select":
      guard let path = call.arguments as? String, path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
        result(false); return
      }
      NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      result(true)
    case "openXunleiShare":
      let args = call.arguments as? [String: String] ?? [:]
      let error = FlutterError(code: "open_xunlei_share", message: "无法打开迅雷分享页", details: nil)
      guard let id = args["id"], id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
        result(error); return
      }
      var components = URLComponents()
      components.scheme = "https"
      components.host = "pan.xunlei.com"
      components.path = "/s/\(id)"
      if let passcode = args["passcode"], !passcode.isEmpty {
        components.queryItems = [URLQueryItem(name: "pwd", value: passcode)]
      }
      guard let url = components.url, NSWorkspace.shared.open(url) else { result(error); return }
      result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }

  static func readCookies(_ store: WKWebsiteDataStore, url: URL, completion: @escaping ([HTTPCookie]) -> Void) {
    store.httpCookieStore.getAllCookies { cookies in
      guard let host = url.host?.lowercased() else { completion([]); return }
      let matches = cookies.filter { cookie in
        let domain = cookie.domain.lowercased()
        let path = cookie.path.isEmpty ? "/" : cookie.path
        let requestedPath = url.path.isEmpty ? "/" : url.path
        return (domain == host || (domain.hasPrefix(".") && (".\(host)").hasSuffix(domain))) &&
          (requestedPath == path || requestedPath.hasPrefix(path.hasSuffix("/") ? path : path + "/")) &&
          (!cookie.isSecure || url.scheme == "https") && (cookie.expiresDate ?? .distantFuture) > Date()
      }
      completion(matches.sorted { $0.path.count > $1.path.count })
    }
  }

  private func session(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let site: LoginSite
    switch call.method {
    case "open": site = Self.quark
    case "openUc": site = Self.uc
    case "openBilibili": site = Self.bilibili
    case "openDouyin": site = Self.douyin
    case "hasDouyinSession":
      Self.readCookies(.default(), url: Self.douyin.cookieURL) { cookies in
        result(Self.douyin.session(cookies) != nil)
      }
      return
    default: result(FlutterMethodNotImplemented); return
    }
    guard login == nil, resolver == nil, let window = window, window.attachedSheet == nil else {
      result(FlutterError(code: "busy", message: "网页登录窗口已打开", details: nil)); return
    }
    let login = MacLogin(site: site, parent: window) { [weak self] cookie in
      self?.login = nil
      if call.method == "openDouyin" { result(cookie != nil) }
      else { result(cookie) }
    }
    self.login = login
    login.open()
  }

  private func douyin(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: String] ?? [:]
    let id = args["requestId"] ?? ""
    if call.method == "cancel" {
      if resolver?.id == id { resolver?.finish(nil) }
      result(nil)
      return
    }
    guard call.method == "resolve" else { result(FlutterMethodNotImplemented); return }
    let error = FlutterError(code: "invalid_work", message: "无法读取抖音视频", details: nil)
    guard !id.isEmpty, let url = httpURL(args["url"]), MacDouyin.accepts(url),
          let script = args["script"], !script.isEmpty, script.utf8.count < 1_048_576 else {
      result(error); return
    }
    guard resolver == nil, login == nil, let window = window, window.attachedSheet == nil else {
      result(FlutterError(code: "busy", message: "网页登录窗口已打开", details: nil)); return
    }
    let resolver = MacDouyin(id: id, url: url, script: script, parent: window) { [weak self] value in
      self?.resolver = nil
      result(value)
    }
    self.resolver = resolver
    resolver.open()
  }
}

private final class MacVideoWindow: NSWindowController, NSWindowDelegate {
  private let player: AVPlayer
  private let finish: (Int?) -> Void

  init(url: URL, title: String, position: Int, finish: @escaping (Int?) -> Void) {
    player = AVPlayer(url: url)
    self.finish = finish
    let view = AVPlayerView()
    view.player = player
    view.controlsStyle = .floating
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 540),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = title
    window.contentView = view
    window.isReleasedWhenClosed = false
    window.center()
    super.init(window: window)
    window.delegate = self
    if position > 0 { player.seek(to: CMTime(value: Int64(position), timescale: 1000)) }
    player.play()
  }

  required init?(coder: NSCoder) { return nil }

  func windowWillClose(_ notification: Notification) {
    player.pause()
    let time = player.currentTime().seconds
    finish(time.isFinite && time >= 0 ? Int(time * 1000) : nil)
  }
}

private enum MacBrowserCredentials {
  private static let base: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "com.cleardownload.lightly.browser",
  ]

  static func handle(_ call: FlutterMethodCall, _ result: FlutterResult) {
    var query = base
    let args = call.arguments as? [String: String] ?? [:]
    if let id = args["id"], !id.isEmpty { query[kSecAttrAccount as String] = id }
    func reply(_ status: OSStatus, value: Any? = nil, allowMissing: Bool = false) {
      if status == errSecSuccess || (allowMissing && status == errSecItemNotFound) { result(value) }
      else { result(FlutterError(code: "keychain", message: "无法访问钥匙串 (\(status))", details: nil)) }
    }
    switch call.method {
    case "list":
      query[kSecReturnAttributes as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitAll
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      let rows = (item as? [[String: Any]] ?? []).compactMap { row -> [String: String]? in
        guard let id = row[kSecAttrAccount as String] as? String,
              let data = row[kSecAttrGeneric as String] as? Data,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              let site = fields["site"], let username = fields["username"] else { return nil }
        return ["id": id, "site": site, "username": username]
      }
      reply(status, value: rows, allowMissing: true)
    case "clear": reply(SecItemDelete(base as CFDictionary), allowMissing: true)
    case "save", "read", "delete":
      guard query[kSecAttrAccount as String] != nil else { reply(errSecParam); return }
      if call.method == "delete" { reply(SecItemDelete(query as CFDictionary), allowMissing: true); return }
      if call.method == "read" {
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        reply(status, value: (item as? Data).flatMap { String(data: $0, encoding: .utf8) }, allowMissing: true)
        return
      }
      guard let password = args["password"], let site = args["site"], let username = args["username"],
            let fields = try? JSONSerialization.data(withJSONObject: ["site": site, "username": username]) else {
        reply(errSecParam); return
      }
      let values: [String: Any] = [kSecAttrGeneric as String: fields, kSecValueData as String: Data(password.utf8)]
      let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
      if status == errSecItemNotFound {
        query.merge(values) { _, value in value }
        reply(SecItemAdd(query as CFDictionary, nil))
      } else { reply(status) }
    default: result(FlutterMethodNotImplemented)
    }
  }
}
