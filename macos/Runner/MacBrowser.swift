import AppKit
import AVFoundation
import FlutterMacOS
import WebKit

func httpURL(_ text: String?) -> URL? {
  guard let text = text, let url = URL(string: text),
        let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
        url.host != nil, url.user == nil, url.password == nil else { return nil }
  return url
}

extension WKWebView {
  @MainActor
  func updateUserAgent(for url: URL) {
    let host = url.host?.lowercased() ?? ""
    let isBilibili = host == "bilibili.com" || host.hasSuffix(".bilibili.com") || host == "b23.tv"
    // Bilibili redirects the default macOS WebKit user agent to its browser-upgrade page.
    let userAgent: String? = isBilibili
      ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"
      : nil
    if customUserAgent != userAgent { customUserAgent = userAgent }
  }
}

@MainActor
final class MacBrowser: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
  @MainActor
  private final class VideoBridge: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    static let world = WKContentWorld.world(name: "LightlyVideoControls")
    static let handler = "lightlyVideoControls"
    static let bitrateHandler = "lightlyVideoBitrate"
    static let playbackPreferences: WKUserScript? = {
      guard let url = Bundle.main.url(forResource: "web_playback_preferences", withExtension: "js"),
            let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
      // The page world also exposes JavaScript properties on custom media elements.
      return WKUserScript(
        source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }()

    static let script: WKUserScript? = {
      guard let url = Bundle.main.url(forResource: "web_video_controls", withExtension: "js"),
            let controls = try? String(contentsOf: url, encoding: .utf8) else { return nil }
      let source = """
        (() => {
          if (!/^https?:$/.test(location.protocol)) return;
          const bridge = window.webkit.messageHandlers.\(handler);
          const sendCast = json => {
            bridge.postMessage({type: 'cast', value: json});
            document.dispatchEvent(new CustomEvent('clear-download-cast-received'));
          };
          const sendDownload = action => bridge.postMessage({type: 'download', value: action});
          const probeVideoBitrate = source => window.webkit.messageHandlers.\(bitrateHandler).postMessage(source);
          \(controls)
        })();
        """
      return WKUserScript(
        source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world)
    }()

    private let receive: (WKScriptMessage) -> Void

    init(receive: @escaping (WKScriptMessage) -> Void) { self.receive = receive }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      receive(message)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
      guard message.webView?.isHidden == false,
            httpURL(message.frameInfo.request.url?.absoluteString) != nil,
            let source = message.body as? String, source.utf8.count <= 32 * 1024,
            let url = httpURL(source), ["mp4", "m4v", "mov"].contains(url.pathExtension.lowercased()) else {
        replyHandler(nil, nil)
        return
      }
      // WebKit can leave the decoded byte counter at zero for AVFoundation playback.
      let asset = AVURLAsset(url: url)
      Task { @MainActor in
        let timeout = Task { @MainActor in
          try? await Task.sleep(nanoseconds: 8_000_000_000)
          if !Task.isCancelled { asset.cancelLoading() }
        }
        defer { timeout.cancel() }
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), tracks.count == 1,
              let bitrate = try? await tracks[0].load(.estimatedDataRate), bitrate.isFinite, bitrate > 0 else {
          replyHandler(nil, nil)
          return
        }
        replyHandler(Double(bitrate), nil)
      }
    }
  }

  @MainActor
  private final class Tab {
    let web: WKWebView
    var observations: [NSKeyValueObservation] = []
    var target: URL?
    var error: Int?
    var videoFrames: [String: WKFrameInfo] = [:]

    init(store: WKWebsiteDataStore, videoBridge: VideoBridge) {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = store
      if #available(macOS 12.3, *) { config.preferences.isElementFullscreenEnabled = true }
      if let script = VideoBridge.playbackPreferences {
        config.userContentController.addUserScript(script)
      }
      if let script = VideoBridge.script {
        config.userContentController.add(videoBridge, contentWorld: VideoBridge.world, name: VideoBridge.handler)
        config.userContentController.addScriptMessageHandler(
          videoBridge, contentWorld: VideoBridge.world, name: VideoBridge.bitrateHandler)
        config.userContentController.addUserScript(script)
      }
      web = WKWebView(frame: .zero, configuration: config)
      if #available(macOS 13.3, *) { web.isInspectable = true }
    }
  }

  private weak var window: NSWindow?
  private weak var host: NSView?
  private let channel: FlutterMethodChannel
  private let privateStore = WKWebsiteDataStore.nonPersistent()
  private let privateWindow = CommandLine.arguments.contains("--private-window")
  private lazy var videoBridge = VideoBridge { [weak self] message in self?.handleVideoMessage(message) }
  private var videoDownloads: [[String: String]] = []
  private var tabs: [Int: Tab] = [:]
  private var selected = -2
  private var top: CGFloat?
  private var right: CGFloat = 0
  private var coversPage = false
  private var menuVisible = false
  private var startupReported = false
  private var resizeObserver: NSObjectProtocol?

  init(window: NSWindow, host: NSView, messenger: FlutterBinaryMessenger) {
    self.window = window
    self.host = host
    channel = FlutterMethodChannel(name: "clear_download/browser", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    resizeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResizeNotification, object: window, queue: .main
    ) { [weak self, weak window] _ in
      DispatchQueue.main.async {
        self?.layout()
        self?.channel.invokeMethod("windowState", arguments: window?.isZoomed ?? false)
      }
    }
  }

  deinit {
    if let observer = resizeObserver { NotificationCenter.default.removeObserver(observer) }
  }

  func prepareForWindowClose(_ completion: @escaping () -> Void) {
    channel.invokeMethod("prepareWindowClose", arguments: nil) { _ in
      DispatchQueue.main.async { completion() }
    }
  }

  private func store(_ id: Int) -> WKWebsiteDataStore {
    tabs[id]?.web.configuration.websiteDataStore ?? (privateWindow ? privateStore : .default())
  }

  private func makeTab(_ id: Int, privatePage: Bool) -> Tab {
    let tab = Tab(store: privatePage ? privateStore : .default(), videoBridge: videoBridge)
    tab.web.navigationDelegate = self
    tab.web.uiDelegate = self
    tab.web.isHidden = true
    host?.addSubview(tab.web, positioned: .above, relativeTo: nil)
    tab.observations = [
      tab.web.observe(\.estimatedProgress) { [weak self] _, _ in DispatchQueue.main.async { self?.sendState(id) } },
      tab.web.observe(\.title) { [weak self] _, _ in DispatchQueue.main.async { self?.sendState(id) } },
      tab.web.observe(\.url) { [weak self] _, _ in DispatchQueue.main.async { self?.sendState(id) } },
      tab.web.observe(\.isLoading) { [weak self] _, _ in DispatchQueue.main.async { self?.sendState(id) } },
    ]
    tabs[id] = tab
    return tab
  }

  private func layout() {
    guard let host = host else { return }
    for (id, tab) in tabs {
      guard id == selected, let top = top, tab.error == nil, !menuVisible, !coversPage else {
        tab.web.isHidden = true
        continue
      }
      let bounds = host.bounds
      let height = max(0, bounds.height - top)
      let width = max(0, bounds.width - right)
      tab.web.frame = CGRect(x: 0, y: host.isFlipped ? top : 0, width: width, height: height)
      tab.web.isHidden = height == 0 || width == 0
    }
  }

  private func state(_ id: Int) -> [String: Any]? {
    guard let tab = tabs[id] else { return nil }
    let web = tab.web
    let url = tab.error == nil ? (web.url ?? tab.target) : tab.target
    var state: [String: Any] = [
      "id": id, "url": url?.absoluteString ?? "", "title": web.title ?? "",
      "back": web.canGoBack, "forward": web.canGoForward,
      "loading": web.isLoading, "progress": web.estimatedProgress,
    ]
    if let error = tab.error {
      state["failed"] = true
      state["errorCode"] = error
    }
    return state
  }

  private func sendState(_ id: Int) {
    if let data = state(id) { channel.invokeMethod("state", arguments: data) }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let id = args["id"] as? Int ?? -2
    let tab = tabs[id]
    switch call.method {
    case "navigate":
      guard id >= 0, let url = httpURL(args["url"] as? String) else {
        result(FlutterError(code: "invalid_url", message: nil, details: nil))
        return
      }
      let page = tab ?? makeTab(id, privatePage: args["private"] as? Bool == true)
      page.target = url
      page.error = nil
      selected = id
      page.web.updateUserAgent(for: url)
      page.web.load(URLRequest(url: url))
      layout()
    case "evaluatePageTranslation":
      guard let web = tab?.web, let script = args["script"] as? String,
            !script.isEmpty, script.utf8.count <= 2 * 1024 * 1024 else {
        result(nil)
        return
      }
      web.evaluateJavaScript(script, in: nil, in: .world(name: "LightlyPageTranslation")) { response in
        result((try? response.get()) as? String)
      }
      return
    case "select":
      if selected != id { window?.makeFirstResponder(host) }
      selected = id
      layout()
    case "close":
      tab?.web.stopLoading()
      tabs.removeValue(forKey: id)?.web.removeFromSuperview()
    case "showBookmarksBar", "hideBookmarksBar":
      // Flutter lays out the bar, then reports the new WebKit bounds via setPageBounds.
      break
    case "setPageBounds":
      top = (args["top"] as? NSNumber).map { CGFloat(truncating: $0) }
      layout()
    case "setQuickTransferLayout":
      right = CGFloat(args["right"] as? Int ?? 0)
      coversPage = right > 0 && (host?.bounds.width ?? 0) < 640
      layout()
      result(true)
      return
    case "setBookmarkMenuRegions":
      menuVisible = !(args["rectangles"] as? [[Int]] ?? []).isEmpty
      layout()
      result(true)
      return
    case "captureBookmarkBackground", "tabPreviewImage":
      guard let web = tab?.web, !web.isHidden else { result(nil); return }
      web.takeSnapshot(with: nil) { image, _ in
        let bitmap = image?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }
        let png = bitmap?.representation(using: .png, properties: [:])
        result(png?.base64EncodedString())
      }
      return
    case "setTabPreviewRegion", "clearTabPreviewRegion":
      result(false)
      return
    case "tabState": result(state(id)); return
    case "takeDownloads":
      let downloads = videoDownloads
      videoDownloads.removeAll()
      result(downloads)
      return
    case "castState":
      guard let tab = tab, let frameId = args["frameId"] as? String,
            let frame = tab.videoFrames[frameId],
            let json = args["json"] as? String,
            let state = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
        result(FlutterError(code: "cast_frame_closed", message: nil, details: nil))
        return
      }
      tab.web.callAsyncJavaScript(
        "document.dispatchEvent(new CustomEvent('clear-download-cast-state', {detail: state}));",
        arguments: ["state": state], in: frame, in: VideoBridge.world
      ) { response in
        switch response {
        case .success: result(nil)
        case .failure: result(FlutterError(code: "cast_frame_closed", message: nil, details: nil))
        }
      }
      return
    case "back": tab?.error = nil; tab?.web.goBack(); layout()
    case "forward": tab?.error = nil; tab?.web.goForward(); layout()
    case "reload":
      if let tab = tab, tab.error != nil, let target = tab.target {
        tab.error = nil
        tab.web.updateUserAgent(for: target)
        tab.web.load(URLRequest(url: target))
        layout()
      } else { tab?.web.reload() }
    case "stop": tab?.web.stopLoading()
    case "windowState":
      result(window?.isZoomed ?? false)
      if !startupReported {
        startupReported = true
        channel.invokeMethod("startupBrowserReady", arguments: true)
      }
      return
    case "minimize": window?.miniaturize(nil)
    case "maximize": window?.zoom(nil)
    case "dragWindow":
      (window as? MainFlutterWindow)?.beginBrowserWindowDrag()
    case "exit":
      window?.performClose(nil)
    case "newWindow":
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.createsNewApplicationInstance = true
      configuration.arguments = ["--browser-window"]
      if args["private"] as? Bool == true { configuration.arguments.append("--private-window") }
      NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
        DispatchQueue.main.async {
          result(error.map { FlutterError(code: "window", message: $0.localizedDescription, details: nil) })
        }
      }
      return
    case "pageSource":
      guard let web = tab?.web else { break }
      web.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] value, _ in
        guard let source = value as? String, let window = self?.window else { return }
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 700, height: 360))
        text.string = source
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let scroll = NSScrollView(frame: text.frame)
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        let alert = NSAlert()
        alert.messageText = "网页源代码"
        alert.accessoryView = scroll
        alert.addButton(withTitle: "关闭")
        alert.beginSheetModal(for: window, completionHandler: nil)
      }
    case "pagePrint":
      if let web = tab?.web, let window = window {
        web.printOperation(with: .shared).runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
      }
    case "pageSave":
      guard let web = tab?.web, let window = window else { break }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "\(web.title ?? "网页").webarchive"
      panel.beginSheetModal(for: window) { response in
        guard response == .OK, let url = panel.url else { return }
        web.createWebArchiveData { data in
          do { try data.get().write(to: url, options: .atomic) }
          catch { NSApp.presentError(error) }
        }
      }
    case "showDownloads": channel.invokeMethod("showDownloads", arguments: nil)
    case "quickTransferClipboardFiles":
      let values = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
      result((values as? [URL] ?? []).map(\.path))
      return
    case "bilibiliBrowserSession":
      MacServices.readCookies(store(id), url: MacServices.bilibili.cookieURL) { cookies in
        result(MacServices.bilibili.session(cookies))
      }
      return
    case "siteCookieHosts":
      store(id).httpCookieStore.getAllCookies { cookies in
        result(Array(Set(cookies.map { $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) })).sorted())
      }
      return
    case "clearBrowsingData":
      let types: Set<String> = (args["type"] as? String) == "cookies"
        ? [WKWebsiteDataTypeCookies] : [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
      store(id).removeData(ofTypes: types, modifiedSince: .distantPast) { result(nil) }
      return
    case "clearSiteCookies", "clearSiteStorage":
      guard let url = httpURL(args["origin"] as? String), let domain = url.host else {
        result(FlutterError(code: "invalid_origin", message: nil, details: nil)); return
      }
      let dataStore = store(id)
      let types = call.method == "clearSiteCookies" ? Set([WKWebsiteDataTypeCookies])
        : WKWebsiteDataStore.allWebsiteDataTypes().subtracting([WKWebsiteDataTypeCookies])
      dataStore.fetchDataRecords(ofTypes: types) { records in
        dataStore.removeData(ofTypes: types, for: records.filter {
          domain == $0.displayName || domain.hasSuffix(".\($0.displayName)")
        }) { result(nil) }
      }
      return
    default: result(FlutterMethodNotImplemented); return
    }
    result(nil)
  }

  private func tabID(_ web: WKWebView) -> Int? {
    tabs.first { $0.value.web === web }?.key
  }

  private func handleVideoMessage(_ message: WKScriptMessage) {
    guard let web = message.webView, let id = tabID(web), let tab = tabs[id],
          let page = httpURL(message.frameInfo.request.url?.absoluteString),
          let body = message.body as? [String: Any],
          let value = body["value"] as? String, value.utf8.count <= 32 * 1024 else { return }
    switch body["type"] as? String {
    case "download":
      guard id == selected, !web.isHidden, videoDownloads.count < 16,
            let download = videoDownload(value, page: page, title: web.title ?? "") else { return }
      videoDownloads.append(download)
    case "cast":
      guard let command = (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String: Any],
            let action = command["action"] as? String,
            ["discover", "start", "close", "remote"].contains(action),
            let request = command["requestId"] as? String, request.count <= 96,
            let document = request.split(separator: ":", maxSplits: 1).first else { return }
      let frameId = String(document)
      if action == "close" {
        guard tab.videoFrames[frameId] != nil else { return }
      } else {
        guard id == selected, !web.isHidden else { return }
      }
      if tab.videoFrames[frameId] == nil, tab.videoFrames.count >= 32,
         let first = tab.videoFrames.keys.first { tab.videoFrames.removeValue(forKey: first) }
      tab.videoFrames[frameId] = message.frameInfo
      channel.invokeMethod("castCommand", arguments: [
        "id": id, "frameId": frameId, "pageUrl": page.absoluteString, "json": value,
      ])
    default: return
    }
  }

  private func videoDownload(_ action: String, page: URL, title: String) -> [String: String]? {
    guard let route = URLComponents(string: action), route.scheme == nil, route.host == nil,
          route.fragment == nil else { return nil }
    func parameter(_ name: String) -> String? {
      let matches = route.queryItems?.filter { $0.name == name } ?? []
      return matches.count == 1 ? matches[0].value : nil
    }
    let host = page.host?.lowercased()
    switch route.path {
    case "/.clear-download/direct-video", "/.clear-download/hls-video", "/.clear-download/dash-video":
      guard let media = httpURL(parameter("url")) else { return nil }
      if route.path == "/.clear-download/direct-video" {
        return ["url": media.absoluteString, "name": ""]
      }
      let kind = route.path == "/.clear-download/hls-video" ? "clear-hls:" : "clear-dash:"
      let name = (parameter("title").flatMap { $0.isEmpty ? nil : $0 } ?? title)
        .components(separatedBy: .newlines).joined(separator: " ").prefix(160)
      return ["url": media.absoluteString, "name": kind + page.absoluteString + "\n" + String(name)]
    case "/.clear-download/youtube-video":
      guard host == "www.youtube.com", page.scheme == "https", page.path == "/watch",
            URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
              $0.name == "v" && $0.value?.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil
            }) == true else { return nil }
      return ["url": page.absoluteString, "name": "clear-youtube"]
    case "/.clear-download/video":
      if host == "www.bilibili.com", page.path.hasPrefix("/video/") {
        return ["url": page.absoluteString, "name": ""]
      }
      guard host == "www.douyin.com", page.scheme == "https" else { return nil }
      if let work = parameter("id"),
         work.range(of: "^[0-9]{8,30}$", options: .regularExpression) != nil {
        return ["url": "https://www.douyin.com/video/" + work, "name": ""]
      }
      let modal = URLComponents(url: page, resolvingAgainstBaseURL: false)?
        .queryItems?.filter { $0.name == "modal_id" } ?? []
      guard page.path.range(of: "^/video/[0-9]{8,30}/?$", options: .regularExpression) != nil ||
              ((page.path == "/jingxuan" || page.path == "/jingxuan/") && modal.count == 1 &&
                modal[0].value?.range(of: "^[0-9]{8,30}$", options: .regularExpression) != nil) else { return nil }
      return ["url": page.absoluteString, "name": ""]
    default: return nil
    }
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    guard let id = tabID(webView), let tab = tabs[id] else { return }
    tab.error = nil
    layout()
    sendState(id)
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    if let id = tabID(webView) { tabs[id]?.videoFrames.removeAll() }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let id = tabID(webView) else { return }
    tabs[id]?.target = webView.url
    sendState(id)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    let failure = error as NSError
    guard !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled),
          let id = tabID(webView), let tab = tabs[id] else { return }
    tab.target = failure.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? tab.target
    tab.error = failure.code
    layout()
    sendState(id)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    if action.shouldPerformDownload { decisionHandler(.download); return }
    if action.targetFrame?.isMainFrame == true {
      guard let url = httpURL(action.request.url?.absoluteString) else {
        decisionHandler(.cancel); return
      }
      webView.updateUserAgent(for: url)
      if let id = tabID(webView) { tabs[id]?.target = url }
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
               decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
    let header = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
    decisionHandler(!response.canShowMIMEType || header?.lowercased().hasPrefix("attachment") == true ? .download : .allow)
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if let url = httpURL(navigationAction.request.url?.absoluteString) {
      channel.invokeMethod("openWebLink", arguments: ["url": url.absoluteString])
    }
    return nil
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    download.delegate = self
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    download.delegate = self
  }

  func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
    guard let window = window else { completionHandler(nil); return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = (suggestedFilename as NSString).lastPathComponent
    panel.beginSheetModal(for: window) { response in
      completionHandler(response == .OK ? panel.url : nil)
    }
  }
}
