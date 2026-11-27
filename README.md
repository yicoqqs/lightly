# 轻（lightly）

支持 Windows、Ubuntu、Intel macOS 和 Android 的浏览器与下载器。Flutter 负责界面，Rust 引擎负责 HTTP/HTTPS 直链、磁力链接和 `.torrent` 文件下载。夸克、UC 网盘和蓝奏云的分享支持预览、勾选文件和免转存下载。UC 分享需要登录时，可在「网盘登录会话」连接账号。

在「新建下载」粘贴夸克分享链接并点击「预览分享」，可以进入子目录并勾选文件。任务轮到下载时才获取直链，文件保存到所选下载目录。

在「新建下载」粘贴迅雷网盘链接或包含提取码的分享文字，点击「预览迅雷分享」，即可进入迅雷官方分享页勾选文件。下载由迅雷客户端处理，保存位置以迅雷客户端设置为准。

Windows x64 版随应用分发启用了 H.264 和 AAC 的 GodwinMix CEF 154（8037 分支）。版本与 SHA-256 校验值在 `windows/runner/cef.cmake`，更新内核后重新构建 Windows 版即可。抖音登录与解析共用 `%LOCALAPPDATA%/ClearDownload/CefBrowser` 下的持久化配置。Android ARM64 版复用 Rust 下载引擎，默认保存到应用专用的下载目录，可从「已完成」打开下载文件。

## 源码结构

- `lib/` 和 `test/` 保存 Flutter 共享代码及测试。`rust-http-engine/` 保存下载引擎。
- `windows/`、`linux/`、`macos/` 和 `android/` 保存各平台的原生代码。`native/` 保存 Windows 与 Ubuntu 共用的 CEF 代码。
- `scripts/` 保存构建、打包和验证脚本。`.tools/`、`build/` 和 `dist/` 存放本地工具、中间产物和可分发安装包。
- 根仓库的 `android/` 对应 Android 兼容版。独立 Android 应用 `io.lightlyapp.browser` 位于单独的 `lightly-android` 仓库，按照该仓库的 README 构建和提交。

## 运行

开发测试时，在项目根目录双击 `运行轻下载.cmd`。脚本增量构建 Flutter 和 Rust 后直接启动程序。代码没有改动时，可以运行 `.\运行轻下载.cmd -SkipBuild` 打开上一次本地构建。本地运行使用现有的账号和任务数据，打开前请先退出其他「轻」窗口。

双击 `dist/lightly-Setup-x64.exe` 安装，然后从开始菜单打开「轻」。也可以从免安装目录 `dist/lightly-0.4.3-cef-windows` 运行 `start.cmd`。程序自动启动 Rust 引擎；关闭程序时，守护脚本会停止引擎并保存任务状态。默认下载目录为 `%USERPROFILE%\Downloads\ClearDownload`。

任务列表和已完成历史保存在 `%LOCALAPPDATA%\ClearDownload\tasks.json`。Rust 引擎的 HTTP 与 BT 任务状态保存在同目录的 `http-tasks` 文件夹。旧版本由 aria2 创建的任务仍显示在历史中；HTTP 和磁力链接可点击重试并以 Rust 引擎重新开始。旧版 `.torrent` 任务需要重新选择原始种子文件。旧版未完成文件不会自动删除。

“下载设置”页面可设置默认目录及 1–16 条 HTTP 连接数。磁力和种子任务通过 DHT、Tracker 发现节点，并对 BT 分片进行校验；磁力链接没有附带 Tracker 时，程序还会尝试三个公开 Tracker。节点可用性和上传速度决定 BT 下载速度，不能保证达到迅雷的 P2SP 加速速度。

新建任务时可确认下载目录。列表提供暂停、继续、打开文件所在目录和复制链接。复制链接适用于 HTTP/HTTPS 与磁力任务；从本地 `.torrent` 文件添加的任务没有原始下载链接。网页地址、网盘分享页和过期的签名地址不能当作文件直链下载。

添加磁力链接时，程序先从节点获取文件列表。勾选需要的文件并确认后才创建下载任务。暂停、继续或重启引擎后会保留原来的文件选择。

桌面版可从地址栏下载按钮右侧打开「文件快传」。可拖入文件或文件夹，选择是否设置配对码，然后邀请另一台设备接收。雷达搜索用于发现同网段设备。复制连接信息可以连接不同网段中可直接访问的发送端。当前快传使用设备直连。

确认下载后，引擎会尝试复用刚解析时发现的节点，同时继续通过 DHT 和 Tracker 找节点。BT 任务会分别显示已校验进度、本轮接收的数据量和近 10 秒实际供数的节点数。

BT 续传时会保存已校验分片记录。重启后，引擎先抽查记录对应的数据。没有记录、记录读取失败或抽查发现不一致时会重新检查本地文件。列表会单独显示本地校验状态。

列表也会显示已连接节点声明拥有的剩余分片数。某个节点收到分片请求后持续 60 秒没有发来数据时，引擎会释放连接和请求，并按退避策略重试。

## 构建与验证

Windows 本地构建固定输出到 `build/windows/local-run`。新产物会先在暂存目录完成校验，随后脚本结束从 `local-run` 启动的进程并替换运行目录。使用 `-SkipBuild` 可以直接运行现有构建。

Windows 构建需要 Visual Studio C++ Build Tools、Windows SDK，以及放在 `.tools/` 下的 Flutter 和 Rust。路径由 `scripts/run-windows.ps1` 读取，脚本会为 Flutter 构建建立英文路径联接。安装包还需要 `.tools/inno-7.1.1/ISCC.exe`。

双击 `打包Windows安装包.bat` 构建并打包。已完成本地构建时，双击 `直接打包Windows安装包.bat` 可用现有构建打包。安装包输出到 `dist/lightly-Setup-x64.exe`。

运行 `flutter test` 验证 Flutter 功能，运行 `cargo test --locked --manifest-path rust-http-engine/Cargo.toml` 验证 Rust 引擎。Windows 上的 `scripts/test-engine.ps1` 验证 BT 种子解析与任务操作，`scripts/test-dart-engine.ps1` 验证 HTTP 分段、暂停与续传。

### Ubuntu x64 构建

准备 Flutter、Rust、CMake、Ninja、C++ 编译器、GTK 3 和 X11 开发库。将 `CEF_ROOT` 指向解压后的 Linux x64 CEF SDK，执行以下命令。

```bash
CEF_ROOT=/path/to/cef-sdk bash scripts/build-ubuntu.sh
```

脚本会构建桌面应用和 Rust 引擎，并输出 `dist/lightly-ubuntu-amd64.deb`。

### Android 兼容版构建

Android 调试构建使用 Android SDK 36、NDK 28.2 和 CMake 3.22.1。将项目映射到纯英文路径后，先执行 `scripts/build-android-engine.ps1 -AndroidSdk <SDK目录>`，再执行 `flutter build apk --debug --target-platform android-arm64`。如运行了 `flutter clean`，打包前需重新生成 Rust 引擎。

### Intel macOS 构建

在已安装 Xcode、Flutter 和 Rust 的 Intel macOS 环境中执行 `bash scripts/build-macos.sh`。GitHub Actions 的 `macOS Intel build` 可在 `macos-15-intel` 上手动运行，完成后下载 `lightly-macos-x86_64` 产物。脚本输出 `dist/lightly-macos-x86_64.dmg`，其中包含应用和 Rust 下载引擎。输出为临时签名测试包，面向用户分发前需用 Developer ID 签名并通过 Apple 公证。

macOS 版复用 Flutter 桌面界面和下载任务，浏览器使用 WebKit，视频播放使用 AVKit。默认下载目录为 `~/Downloads/ClearDownload`，应用数据位于 `~/Library/Application Support/ClearDownload`，保存的浏览器密码和网盘会话使用 macOS 钥匙串。ED2K 需要可用的 Intel `amuled` 和 `amulecmd`，程序在 `/usr/local/bin` 查找，也支持 `CLEAR_DOWNLOAD_AMULE_BIN` 指定所在目录。部分视频下载及合并需要 FFmpeg、yt-dlp 或 Node.js。可将独立的 Intel Mach-O 可执行文件路径传给 `LIGHTLY_MACOS_FFMPEG` 和 `LIGHTLY_MACOS_YTDLP` 打包随附。

## 当前限制

- macOS 使用 WebKit 的网页和开发者工具能力。Windows CEF 内嵌开发者工具、手机模拟、原生跨窗口拖动和 Windows 无线投屏入口尚未移植。AVKit 支持的视频格式和播放控制与 Windows 的 mpv 播放器有所不同。

- Android 启动后显示浏览器的新标签页。「下载」从浏览器工具栏打开，切回网页时保留标签和下载任务。网页下载和系统分享的下载链接会进入同一下载入口。可从浏览器菜单打开本地 PDF 和视频，也可从已完成列表另存文件。已下载的视频可搜索同一局域网内的 DLNA 电视。系统前台服务会在有下载时运行，强行停止应用会终止下载。
- Windows 和 Android 共用浏览器地址栏、菜单操作和下载标签切换规则。Windows 将标签平铺在顶部，Android 从底部工具栏打开标签列表。关闭下载标签会回到之前浏览的网页，下载任务可继续运行。
- Android 浏览器从「设置 → 同步」使用与 Windows 同一套 GitHub Gist 或 Gitee 代码片段同步，同步书签、设置和网站密码。手机的下载目录由设备决定，访问 Key 和同步密码通过 Android Keystore 保护。
- Android 播放器使用系统解码器，支持的容器和编解码器取决于设备。B 站下载支持站点返回的单文件直链。ED2K、YouTube 和 HLS/DASH 视频下载仍需适配。
- 夸克分享的自动转存回退尚未接入。
- 磁力任务若无法发现持有元数据的节点，将保持在查找状态；此时可以导入相应 `.torrent` 文件。BT 下载没有迅雷的私有节点网络或云加速。

## HTTP 分段与文件校验

“下载设置”中的全局 HTTP 限速以 KiB/s 为单位，所有运行中的 HTTP 任务共享这个上限。保存后即时生效，填 0 表示不限速。

HTTP、磁力链接和种子文件默认合计同时下载 3 个任务，可在“下载设置”中调整为 1–16 个。其余任务按加入队列的顺序自动启动。手动暂停的任务重启后仍保持暂停，点击继续后加入队尾。降低上限时，运行中的任务继续下载，等并发数低于新上限才启动下一条。打开磁力链接或本地种子文件后可勾选需要下载的文件。

「新建下载」支持粘贴公开 GitHub 仓库主页以下载默认分支的 ZIP，也支持粘贴 GitHub 文件页以下载原始文件。

支持 Range 的 HTTP 任务按字节顺序发放分段。测到速度后，新段以平均单连接约 5 秒的下载量为目标，常规范围为 256 KiB 到 4 MiB。收尾时按连接数缩小新段，最小目标为 64 KiB。续传会跳过已经写入的区间。

已有可信 SHA256 的 HTTP 任务下载完成后，引擎会校验文件，校验通过后才发布到目标路径。

运行 `python scripts/http_integrity_test.py` 可验证 HTTP 分段、连接切换、暂停续传和文件校验。
