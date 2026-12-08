import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var browser: MacBrowser?
  private var services: MacServices?
  private var closingWindow = false
  private var leftMouseDownEvent: NSEvent?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let messenger = flutterViewController.engine.binaryMessenger
    browser = MacBrowser(window: self, host: flutterViewController.view, messenger: messenger)
    services = MacServices(window: self, messenger: messenger)

    super.awakeFromNib()
    styleMask.insert(.fullSizeContentView)
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    standardWindowButton(.closeButton)?.target = self
    standardWindowButton(.closeButton)?.action = #selector(performClose(_:))
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .leftMouseDown {
      leftMouseDownEvent = event
    } else if event.type == .leftMouseUp {
      leftMouseDownEvent = nil
    }
    super.sendEvent(event)
  }

  func beginBrowserWindowDrag() {
    // Flutter recognizes the drag after mouse-down, which AppKit needs to start it.
    guard let event = leftMouseDownEvent, NSEvent.pressedMouseButtons & 1 != 0,
          !styleMask.contains(.fullScreen) else { return }
    leftMouseDownEvent = nil
    performDrag(with: event)
  }

  override func performClose(_ sender: Any?) {
    guard let browser = browser else {
      super.performClose(sender)
      return
    }
    guard !closingWindow else { return }
    closingWindow = true
    browser.prepareForWindowClose { [weak self] in
      self?.finishClosingWindow()
    }
  }

  private func finishClosingWindow() {
    // performClose replays the standard close button, which already calls this window's override.
    close()
    closingWindow = false
  }
}
