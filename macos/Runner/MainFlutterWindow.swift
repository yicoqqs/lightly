import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var browser: MacBrowser?
  private var services: MacServices?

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
  }
}
