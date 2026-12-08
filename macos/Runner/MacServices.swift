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

@MainActor
private final class MacVideoWindow: NSWindowController, NSWindowDelegate, NSPopoverDelegate {
  private static let volumePreference = "player.volume"
  private static let ratePreference = "player.rate"
  private let player: AVPlayer
  private let playerView = AVPlayerView()
  private let finish: (Int?) -> Void
  private let videoInfo = MacVideoInfoPanel()
  private let infoPopover = NSPopover()
  private var infoTimer: Timer?
  private var sourceTask: Task<Void, Never>?
  private var sourceSize: CGSize?
  private var sourceFPS: Double?
  private var sourceBitrate: Double?
  private var volumeObservation: NSKeyValueObservation?
  private var rateObservation: NSKeyValueObservation?

  init(url: URL, title: String, position: Int, finish: @escaping (Int?) -> Void) {
    player = AVPlayer(url: url)
    self.finish = finish
    playerView.player = player
    playerView.controlsStyle = .floating
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 540),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    window.center()
    super.init(window: window)
    window.delegate = self
    let content = NSView()
    window.contentView = content
    let infoButton = NSButton(title: "!", target: self, action: #selector(toggleVideoInfo(_:)))
    if let icon = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: "视频信息") {
      infoButton.image = icon
      infoButton.imagePosition = .imageOnly
    }
    infoButton.bezelStyle = .texturedRounded
    infoButton.appearance = NSAppearance(named: .darkAqua)
    infoButton.toolTip = "视频信息"
    infoButton.setAccessibilityLabel("视频信息")
    for child in [playerView, infoButton] {
      child.translatesAutoresizingMaskIntoConstraints = false
      content.addSubview(child)
    }
    NSLayoutConstraint.activate([
      playerView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      playerView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      playerView.topAnchor.constraint(equalTo: content.topAnchor),
      playerView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
      infoButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
      infoButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: 12),
      infoButton.widthAnchor.constraint(equalToConstant: 34),
      infoButton.heightAnchor.constraint(equalToConstant: 28),
    ])
    infoPopover.contentViewController = videoInfo
    infoPopover.contentSize = NSSize(width: 240, height: 190)
    infoPopover.appearance = NSAppearance(named: .darkAqua)
    infoPopover.behavior = .transient
    infoPopover.delegate = self
    let preferences = UserDefaults.standard
    if let volume = preferences.object(forKey: Self.volumePreference) as? NSNumber,
       (0...1).contains(volume.floatValue) {
      player.volume = volume.floatValue
    }
    volumeObservation = player.observe(\.volume, options: [.new]) { _, change in
      if let volume = change.newValue, (0...1).contains(volume) {
        preferences.set(volume, forKey: Self.volumePreference)
      }
    }
    if #available(macOS 13.0, *) {
      let rate = preferences.float(forKey: Self.ratePreference)
      if rate.isFinite, rate > 0 { player.defaultRate = rate }
      rateObservation = player.observe(\.defaultRate, options: [.new]) { _, change in
        if let rate = change.newValue, rate.isFinite, rate > 0 {
          preferences.set(rate, forKey: Self.ratePreference)
        }
      }
    }
    if position > 0 { player.seek(to: CMTime(value: Int64(position), timescale: 1000)) }
    player.play()
  }

  required init?(coder: NSCoder) { return nil }

  @objc private func toggleVideoInfo(_ button: NSButton) {
    if infoPopover.isShown {
      infoPopover.performClose(button)
      return
    }
    infoPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    readSourceInfo()
    updateVideoInfo()
    infoTimer?.invalidate()
    infoTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.updateVideoInfo() }
    }
  }

  private func readSourceInfo() {
    guard sourceTask == nil, let item = player.currentItem else { return }
    sourceTask = Task { @MainActor [weak self] in
      guard let tracks = try? await item.asset.loadTracks(withMediaType: .video),
            let track = tracks.first else { return }
      let size = try? await track.load(.naturalSize)
      let fps = try? await track.load(.nominalFrameRate)
      let bitrate = try? await track.load(.estimatedDataRate)
      guard !Task.isCancelled, let self = self else { return }
      self.sourceSize = size
      self.sourceFPS = fps.map { Double($0) }
      self.sourceBitrate = bitrate.map { Double($0) }
      self.updateVideoInfo()
    }
  }

  private func updateVideoInfo() {
    guard infoPopover.isShown, let item = player.currentItem else { return }
    let visibleVideo = playerView.videoBounds.intersection(playerView.bounds)
    let outputSize = visibleVideo.isEmpty ? CGSize.zero : playerView.convertToBacking(visibleVideo).size
    var outputFPS: Double?
    if item.status == .readyToPlay && outputSize.width > 0 && outputSize.height > 0 {
      if player.timeControlStatus != .playing {
        outputFPS = 0
      } else if let sourceFPS = sourceFPS, sourceFPS.isFinite, sourceFPS > 0 {
        let fpsAtSpeed = sourceFPS * Double(abs(player.rate))
        let displayFPS = Double(playerView.window?.screen?.maximumFramesPerSecond ?? 0)
        outputFPS = displayFPS > 0 ? min(fpsAtSpeed, displayFPS) : fpsAtSpeed
      }
    }
    videoInfo.update(sourceSize: sourceSize ?? item.presentationSize, sourceFPS: sourceFPS,
      bitrate: sourceBitrate, outputSize: outputSize, outputFPS: outputFPS)
  }

  func popoverDidClose(_ notification: Notification) {
    infoTimer?.invalidate()
    infoTimer = nil
  }

  func windowWillClose(_ notification: Notification) {
    infoPopover.close()
    infoTimer?.invalidate()
    sourceTask?.cancel()
    player.pause()
    let time = player.currentTime().seconds
    finish(time.isFinite && time >= 0 ? Int(time * 1000) : nil)
  }
}

@MainActor
private final class MacVideoInfoPanel: NSViewController {
  private let source = (0..<3).map { _ in NSTextField(labelWithString: "暂不可用") }
  private let output = (0..<3).map { _ in NSTextField(labelWithString: "暂不可用") }
  private let numbers: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.maximumFractionDigits = 2
    formatter.usesGroupingSeparator = false
    return formatter
  }()

  override func loadView() {
    view = NSView()
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -10),
    ])

    for (title, values) in [("视频源", source), ("播放输出", output)] {
      if title == "播放输出" {
        let divider = NSBox()
        divider.boxType = .separator
        stack.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
      }
      let heading = NSTextField(labelWithString: title)
      heading.textColor = NSColor(srgbRed: 0.50, green: 0.81, blue: 0.75, alpha: 1)
      heading.font = .systemFont(ofSize: 13, weight: .semibold)
      stack.addArrangedSubview(heading)
      let grid = NSGridView(views: zip(["分辨率", "帧率", "码率"], values).map { text, value -> [NSView] in
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        return [label, value]
      })
      grid.rowSpacing = 3
      grid.columnSpacing = 10
      grid.column(at: 0).xPlacement = .leading
      grid.column(at: 1).xPlacement = .trailing
      stack.addArrangedSubview(grid)
      grid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
  }

  func update(sourceSize: CGSize, sourceFPS: Double?, bitrate: Double?, outputSize: CGSize, outputFPS: Double?) {
    func dimensions(_ size: CGSize) -> String {
      guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
        return "暂不可用"
      }
      return "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))"
    }
    func fps(_ value: Double?, estimated: Bool) -> String {
      guard let value = value, value.isFinite, value >= 0 else { return "暂不可用" }
      let formatted = numbers.string(from: NSNumber(value: value)) ?? "0"
      return (estimated && value > 0 ? "≈ " : "") + formatted + " fps"
    }

    var bitrateText = "暂不可用"
    if let bitrate = bitrate, bitrate.isFinite, bitrate > 0 {
      let mbps = bitrate >= 1_000_000
      let formatted = numbers.string(from: NSNumber(value: bitrate / (mbps ? 1_000_000 : 1_000))) ?? "0"
      bitrateText = "≈ \(formatted) \(mbps ? "Mbps" : "kbps")"
    }
    source[0].stringValue = dimensions(sourceSize)
    source[1].stringValue = fps(sourceFPS.flatMap { $0 > 0 ? $0 : nil }, estimated: false)
    source[2].stringValue = bitrateText
    output[0].stringValue = dimensions(outputSize)
    output[1].stringValue = fps(outputFPS, estimated: true)
    output[2].stringValue = bitrateText == "暂不可用" ? bitrateText : "原码流 · \(bitrateText)"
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
