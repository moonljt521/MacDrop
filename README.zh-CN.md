# MoonDrop

[English](README.md) | **简体中文**

在同一局域网内的 **Mac、iPhone、Android** 之间原生直传文件。不经过云端，没有账号，也没有第三方服务器——文件在设备之间直接流动。

| 平台 | 技术栈 | 目录 | 最低系统 | 版本 |
|---|---|---|---|---|
| macOS | Swift · AppKit | [`macos/`](macos) | macOS 13 | 1.6.2 |
| iOS | Swift · SwiftUI · Network.framework | [`ios/`](ios) | iOS 16 | 1.6.2 |
| Android | Kotlin · 平台原生 API | [`android/`](android) | Android 10（API 29） | 1.6.2 |

> 产品名是 MoonDrop；代码仓库与局域网协议沿用原来的 `macdrop` 标识（`_macdrop._tcp`、`com.macdrop.*`），以保证已安装的旧版本仍能互通。

## 功能

- Bonjour 自动发现，并自带自愈（解析重试、广播重发、无回调看门狗）
- 组播被屏蔽的网络里可用「扫描局域网设备」或手动填 IP 兜底
- 附近连着别的 Wi-Fi 的 Apple 设备也会列出来（标「点对点」，走 AWDL 直连）；Android 设备必须同一 Wi-Fi
- 三端都能自定义本机显示名（macOS：菜单栏 → 重命名本机；iOS / Android：本机 → 重命名本机）
- 发送文件，或直接从相册挑图片/视频发（iOS / Android 有「从相册发送」，macOS 菜单里有「从相册发送…」）
- macOS 端 ⌘C 复制文字后按全局快捷键 ⌃⌥V（或菜单栏 → 发送剪贴板文字）即可存成 `剪贴板-时间戳.txt` 发出去；圆形悬浮窗上右键 → 粘贴并发送 也行；支持拖文字的 App 还可以直接拖进悬浮窗（接收端就是普通 txt，移动端无需改动）
- 任意平台互收，发送与接收两端都有进度
- 支持从其他 App 打开或分享（iOS：用 MoonDrop 打开 / 分享；Android：系统分享面板）
- 进入 App 自动把剪贴板里的文字存成 txt 排进待发送区，等你选设备再发（iOS / Android，可在设置里关闭）
- 连接详情里显示当前 Wi-Fi 名，找不到设备时一眼看出是不是不在同一个网络（iOS / Android，需授权定位才能读到名字）
- 点击已接收文件可用系统查看器预览；iOS 上文件夹可在 App 内浏览
- 收到的图片/视频在相册里只出现一份（iOS 与 Android；Android 的开关决定媒体是否直接落进 MoonDrop 相册目录）
- 「已发送」「已接收」都有记录，可一键清空（清空已接收会删掉普通文件，已存入系统相册的图片/视频保留）
- 交付前校验字节数，坏文件不会被当成完整文件
- 信任某台设备后，它再发文件就直接接收，不再逐次点「接收」（三端都可，接收方的设置/菜单栏里能随时取消信任）
- App 不在前台时改走通知：收到文件直接在通知上「接收 / 拒绝」，接收完成也会推一条，点进去就是传输记录（iOS / Android）

## 工作原理

```
发送端                                  接收端
┌────────────┐  POST /macdrop/begin   ┌────────────┐
│ 2 MiB      │ ────────────────────► │ 暂存       │
│ 分块 +     │  POST /macdrop/chunk   │ 字节数校验 │
│ 偏移量     │ ────────────────────► │ 交付       │
└────────────┘  POST /macdrop/finish  └────────────┘
```

- **发现** — Bonjour `_macdrop._tcp`；解析失败会重试、回前台会重新广播、长时间没有回调会重启浏览。实例名在全网段必须唯一，重名时自动换成「名字 (2)」，否则后发布的那台会一直隐身。只有设备真正离线时才从列表移除。
- **兜底** — 组播被屏蔽的网络里可用「扫描局域网设备」直接探测同网段 52345 端口，也可按 IP 手动添加。
- **传输** — HTTP/1.1 + keep-alive；2 MiB 分块最多 3 路连接并发发送，每块确认后才继续。
- **完整性** — 接收端比对已写字节数与声明大小，不一致直接拒收。
- **信任** — 发送端在 `/macdrop/begin` 里带上自己的设备 ID（`fromid`）。接收端记住被信任的 ID，之后的请求直接回 200 建立会话，不再弹确认框；旧版本不发 `fromid`，退回到按设备名判断。
- **交付** — macOS / iOS 校验通过后移动到目标位置；Android 发布待生效的 `MediaStore` 条目。`MediaStore` 的集合只是同一张表按 MIME 划分的视图（放在 `Download/` 里的 JPG 同样会被图库索引），所以 Android 把图片/视频直接写进 `Pictures/MoonDrop` 或 `Movies/MoonDrop`，不再复制第二份。

### 接口

| 方法 | 路径 | 用途 |
|---|---|---|
| GET | `/macdrop/ping` | 健康检查：设备名、端口与设备类型（`mac` / `phone` / `pad`） |
| POST | `/macdrop/begin?id=&name=&path=&size=&root=&from=&fromid=` | 声明传输并创建暂存文件（`fromid` 是发送方设备 ID，接收端据此识别已信任的设备） |
| POST | `/macdrop/chunk?id=&offset=` | 追加分块（请求体为原始字节） |
| POST | `/macdrop/finish?id=` | 校验并交付 |
| POST | `/macdrop/abort?id=` | 丢弃未完成的传输 |

默认端口 `52345`；被占用时自动改用随机端口，并通过 Bonjour 广播真实端口。

## 构建与运行

### macOS

```bash
cd macos && ./build-app.sh      # 产出 dist/MoonDrop.app 与 dist/MoonDrop.zip
```

在目标 Mac 上解压后运行 `install.command`：退出正在运行的旧版、安装到 `/Applications/MoonDrop.app`、清除隔离属性并启动。

### iOS

需要 Xcode 16+ 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
cd ios
xcodegen generate
open MoonDropMobile.xcodeproj      # 选择开发团队后运行到真机
```

命令行出 release 包（真机安装）：

```bash
cd ios
xcodegen generate
xcodebuild -project MoonDropMobile.xcodeproj -target MoonDropMobile \
    -sdk iphoneos26.2 -configuration Release build
# 产物：ios/build/Release-iphoneos/MoonDrop.app
xcrun devicectl device install app --device <设备ID> \
    ios/build/Release-iphoneos/MoonDrop.app
```

> 用 `-target ... -sdk ...` 而不是 `-scheme ... -destination ...`：后者要解析设备目标，
> 在没装 iOS 模拟器 runtime 的机器上会报「iOS 26.2 is not installed」而直接失败。
> 另外代码用了 iOS 26 才有的 SwiftUI API（`sharedBackgroundVisibility`），
> 编译必须用 Xcode 26+ 的 SDK，用 Xcode 16.2 会报符号不存在。

首次启动会请求「本地网络」权限。收到的文件位于 **文件 → 我的 iPhone → MoonDrop → Received**。

### Android

需要 JDK 17+ 与 API 36 SDK。

```bash
cd android && ./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

`debug` 与 `release` 都用项目正式签名，所以调试包能覆盖已安装的发布包，反之亦然。密钥配置放在不入库的 `android/keystore.properties`：

```properties
storeFile=keystore/moondrop-release.jks
storePassword=…
keyAlias=moondrop
keyPassword=…
```

请备份 `keystore/moondrop-release.jks` 和口令——丢失后新包就无法再覆盖升级已安装的 App。缺少该文件时构建会直接报错，不会产出未签名或 debug 签名的发布包。

普通文件发布到 **下载/来自另一台Mac**；默认设置下，图片/视频直接写入 **Pictures/MoonDrop**、**Movies/MoonDrop**，这本身就是唯一的一份，不会额外复制。接收端以 `connectedDevice` 前台服务运行（不受 Android 15+ `dataSync` 后台 6 小时超时限制），Service 自持组播锁并在网络/IP 变化时自动重注册广播；默认开启「后台保活自检」，用系统闹钟定期（约每分钟，休眠下由系统调度）短暂唤醒验证本地 HTTP 端口、失效自动重建（不长期持有 WakeLock）。

> 注意：常驻通知由 SystemUI 托管、Bonjour 由系统守护进程响应、TCP 握手由内核完成——这三样都正常时，App 进程仍可能被 ROM 的后台策略冻结。若锁屏/切后台后收不到，请按首页「后台接收与保活」提示关闭电池优化；小米/红米还需把「应用智能省电 / 省电策略」设为「无限制」、允许自启动并在最近任务加锁。Mac 发送端遇到对端连接超时时会在 90 秒可取消窗口内自动重试等待唤醒，明确拒绝（403）则立即失败。

## 使用

1. 两台设备都打开 MoonDrop，连接同一网络。
2. 发送：选择文件、从相册挑图片/视频（或在 macOS 上把文件/选中的文字拖到悬浮窗）；iOS 与 Android 会询问目标设备。
3. 接收端提示已收到的文件——点击可预览，用「分享」可继续转发；图片/视频直接落在系统相册里，不会再另存一份。

记录：「已发送」和「已接收」各有一份列表，标题栏的「清空」可以一键清掉（清空已接收会删掉下载的普通文件；已存入系统相册的图片/视频两端都保留，Android 上只是从列表移除——App 记住清空时间，把更早的相册条目过滤掉）。

想让列表更好认：macOS 菜单栏 → **重命名本机**，iOS / Android 在「本机」卡片里重命名。别的设备就显示这个名字。

看不见设备时（都在同一 Wi-Fi、App 都开着）：先看「本机」卡片里的地址与广播状态，再用 **扫描局域网设备**；仍不行就手动填对端 IP。列表里带「点对点」标记的设备连的是别的 Wi-Fi，靠 AirDrop 同款的直连通道，只有 Apple 设备能做到。

从其他 App 发送时：Android 用 **分享 → MoonDrop**，iOS 用 **用 MoonDrop 打开 / 分享 → MoonDrop**。文件先进入待发送区，选好目标后才会真正发送。

## 数据位置

| 内容 | 路径 |
|---|---|
| 配置 | `UserDefaults`（`com.macdrop.settings.v1`） |
| 本机名 | macOS 同一份配置；iOS `com.macdrop.mobile.deviceName`；Android `macdrop/device_name`（未设置时用主机名 / 机型名） |
| 暂存 | `~/Library/Application Support/MoonDrop/.staging`（macOS）、应用沙盒（移动端） |
| 传输日志 | `~/Library/Application Support/MoonDrop/logs/transfer.log` |
| 收到的文件 | `~/Downloads/来自另一台Mac`（macOS）、`Download/来自另一台Mac`（Android，非媒体文件）、`文件 → 我的 iPhone → MoonDrop → Received`（iOS） |
| 收到的图片/视频 | 系统相册（iOS）、`Pictures/MoonDrop` 与 `Movies/MoonDrop`（Android 默认落点，就是收到的那一份，不是副本） |

## 测试

```bash
cd macos
./test-e2e.sh 52399      # 分块传输、SHA256、同名避让、暂存清理
./test-discovery.sh      # 双实例：互相发现、不自发现、同名设备
./test-multi-file.sh     # 多文件：一次拖选超过接收端并发上限也能全部送达
./test-text-send.sh      # 拖文字：存成 剪贴板-时间戳.txt 走文件通道，内容一字不差
```

## 安全

- 明文 HTTP：流量**不加密**，接收端**不校验**发送方身份。
- 能访问该端口的主机可以发起传输请求，但每一批文件都必须由接收方明确确认；确认前不会创建暂存文件，拒绝后不会进入已接收列表或相册。
- 对端提供的文件名会被清洗，分块偏移与大小有边界校验，已有文件不会被覆盖。
- `/macdrop/quit` 仅接受 loopback 调用，且只有 macOS 端存在。

## 已知边界

- 传输不可续传，中断即丢弃，需要重发。
- iOS 切到后台会暂停发现与监听（回到前台会自动重新广播）；大文件请让接收端留在前台。Android 靠 `connectedDevice` 前台服务 + 组播锁 + 定时闹钟自检维持；厂商 ROM 的省电冻结仍需按系统提示关闭电池优化（小米需设为「无限制」）。
- 跨 Wi-Fi 只对 Apple 设备成立（点对点 AWDL）；Android 设备必须同一 Wi-Fi。
- 扫描只能找到监听默认端口 52345 的设备；开了客户端隔离（AP isolation）的网络里单播也不通，任何局域网方案都无解。
- 只校验字节数，不校验内容哈希。
- Android 的已接收列表是平铺的，看不出目录层级。

## 目录结构

```
macos/    Swift Package + AppKit 菜单栏应用
ios/      SwiftUI 应用（XcodeGen），含分享扩展
android/  Kotlin 应用（Gradle）
assets/   图标源文件
tools/    图标生成脚本
```

## 开发备注

- Swift 6 改了多个 `NetService` API，老写法无法编译。
- 校验 `sockaddr` 长度：IPv4 是 16 字节，不能用 `sockaddr_storage.size`。
- Bonjour 也会发现本机自己的广播，按「解析到的地址属于本机网卡 + 端口等于自己的监听端口」过滤，不能按显示名过滤。
- 实例名撞车时第二台的发布会直接失败（`didNotPublish`，-72001）并永远不被发现，必须退避重试并加「 (2)」后缀；`macos/test-discovery.sh` 验证 5 覆盖这一条。
- iOS 挂起时会收回已发布的 Bonjour 记录，回到前台必须重新广播。
- macOS 用稳定的 Apple Development 身份签名：ad-hoc 每次重装都会重置「本地网络」权限，届时设备列表正常但发送报 `NSURLError -1009`。
- 分发 zip 而非 `.app` 目录，避免 AppleDouble 文件破坏签名。
- Android 相册重复：`MediaStore` 的集合只是同一张表按 MIME 划分的视图，放在 `Download/` 里的 JPG 同样会被图库索引。别再「先存下载、再复制一份到 `Pictures/`」——在 `save()` 里一次性把媒体写进最终相册目录，并让已接收列表同时查询所有落点目录。
- 清空不能删相册资产：Android 只删 `Downloads` 条目并记一个清空时间戳（秒），`Images` / `Video` 查询加 `DATE_ADDED > 清空时间`（时间戳回退 1 秒，避免同一秒新收的文件被永久隐藏）。旧照片留在系统相册，列表看起来是空的。
- Android 发送相册 / 云盘等 `content://` 文件时不能信 `OpenableColumns.SIZE`（媒体库缓存会偏大偏小，云端原图还会提前 EOF）：接收端按 `begin` 声明的 size 逐块严格校验（末块 = size - offset），差几个字节就回 400「分块大小不符」。现在 `resolveFile` 优先取 `openFileDescriptor().statSize`，发送前把 content:// 文件先读进缓存、按实际读到的字节数定长（> 128 MB 的大视频除外）；读到的比声明的短会重读一次，仍短就报「读取不完整」而不是发出去让对端回 400。
- 接收端同时在收的文件数有上限（8）。发送端如果一次性把所有文件的会话都建出来，第 9 个会被拒（429）导致整个传输失败 —— 现在改成分批建会话：建一批 → 传完这批（`finish` 会让接收端释放槽位）→ 再建下一批。`macos/test-multi-file.sh` 覆盖这一条。
- macOS 发送端不要在 `URLSession` 的回调里阻塞等另一个请求：它的完成回调跑在**串行**队列上，在回调里 `semaphore.wait()` 等下一个请求的回调会直接死锁（表现为「会话都建好了，但一个分块都发不出去」）。空文件的收尾必须交给工作线程做，不能在回调线程上做。
- iOS 图标没有放在资源目录的 `AppIcon.appiconset` 里，而是用散装 PNG + `CFBundleIconFiles` 声明：actool 编译含设备 idiom 的图标集时要把模拟器平台一起裁剪，强制要求本机装过模拟器 runtime（没有就报 `No available simulator runtypes for platform iphonesimulator`）。资源目录里只留 1024 的 marketing 图标，设备尺寸的 PNG 作为普通资源打包。**在装了模拟器 runtime 的机器上建议改回资源目录图标**。
