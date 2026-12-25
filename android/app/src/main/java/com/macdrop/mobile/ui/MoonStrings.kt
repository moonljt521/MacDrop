package com.macdrop.mobile.ui

import java.util.Locale

/**
 * 运行时文案表：键是界面上原本写死的中文，值是对应的英文。
 *
 * 不抽 strings.xml 是有意的——整个界面都是代码构建的原生 View，
 * 这张表让「改语言」只是换一次查表结果，不需要给每个 View 找资源 id。
 */
object MoonStrings {

    var language: String = "zh"

    val isEnglish: Boolean get() = language == "en"

    fun t(zh: String): String = if (isEnglish) ENGLISH[zh] ?: zh else zh

    fun f(zhFormat: String, vararg args: Any?): String =
        String.format(locale(), t(zhFormat), *args)

    fun locale(): Locale = if (isEnglish) Locale.ENGLISH else Locale.forLanguageTag("zh-Hans")

    private val ENGLISH: Map<String, String> = mapOf(
        // 主屏
        "设置与更多" to "Settings & More",
        "启动中" to "Starting",
        "未连接" to "Offline",
        "可接收" to "Ready",
        "广播未上线" to "Not discoverable",
        "%s，%s，查看连接详情或重命名" to "%s, %s. View connection details or rename",
        "发送到附近" to "Nearby",
        "大文件传输中，请保持 MoonDrop 在前台" to "Large file transfer in progress. Keep MoonDrop open.",
        "重新扫描" to "Scan Again",
        "正在扫描" to "Scanning",
        "正在扫描 · 本次找到 %d 台设备" to "Scanning · %d devices found",
        "正在扫描 · 正在逐个探测局域网地址" to "Scanning · Probing local network addresses",
        "正在扫描局域网" to "Scanning the Local Network",
        "正在逐个探测同网段的设备" to "Probing devices on this network",
        "手动连接" to "Manual",
        "选择设备并发送" to "Choose a device and send",
        "取消" to "Cancel",
        "选择文件" to "Choose File",
        "相册" to "Photos",
        "最近传输" to "Recent",
        "暂无传输记录 · 查看全部" to "No transfers yet · View all",

        // 设置
        "设置" to "Settings",
        "外观" to "Appearance",
        "跟随系统" to "System",
        "浅色" to "Light",
        "深色" to "Dark",
        "语言" to "Language",
        "外观：跟随系统" to "Appearance: System",
        "外观：浅色" to "Appearance: Light",
        "外观：深色" to "Appearance: Dark",
        "语言：简体中文" to "Language: 简体中文",
        "语言：English" to "Language: English",
        "收到的照片自动存入相册" to "Save received photos to Photos automatically",
        "自动捕获剪贴板文本" to "Auto-capture clipboard text",
        "剪贴板" to "Clipboard",

        // 信任设备
        "信任此设备，以后自动接收" to "Trust this device and accept automatically",
        "信任 %s，以后它发来的文件会自动接收" to
            "Trust %s; files from it will be accepted automatically",
        "信任的设备" to "Trusted devices",
        "未信任" to "None",
        "%d 台" to "%d",
        "被信任的设备发文件时会直接接收，不再询问。点按可取消信任。" to
            "Files from trusted devices are accepted without asking. Tap one to stop trusting it.",
        "还没有信任的设备" to "No trusted devices yet",
        "收到文件时勾选「信任此设备」，之后就会直接接收" to
            "Tick “Trust this device” when receiving to accept its files automatically",
        "发文件时自动接收" to "Accepted automatically",
        "取消信任" to "Stop trusting",
        "已取消信任「%s」" to "Stopped trusting “%s”",
        "已信任 %s，自动接收中" to "Trusted %s · receiving automatically",
        "剪贴板里的文本已存成 txt，请选择接收设备" to
            "Clipboard text saved as a .txt file. Choose a device to send to.",
        "手机" to "Phone",
        "平板" to "Tablet",
        "电脑" to "Computer",
        "%s，%s，%s:%d，点按发送文件" to
            "%s, %s, %s:%d, double tap to send",

        // Wi-Fi
        "已连接 · 轻点显示名称" to "Connected · tap to show the name",
        "已连接 · 轻点去设置" to "Connected · tap to open settings",
        "已连接 · 名称不可用" to "Connected · name unavailable",
        "已连接 · 需要精确位置" to "Connected · needs precise location",
        "已连接 · 需要附近设备权限" to "Connected · needs Nearby devices permission",
        "已连接 · 需开启系统定位" to "Connected · needs system location on",
        "仍无法读取 Wi-Fi 名称" to "Still can't read the Wi-Fi name",
        "无法打开系统设置" to "Couldn't open System Settings",
        "当前 Wi-Fi：%s · 发现后即可发送" to
            "Current Wi-Fi: %s · send as soon as a device appears",
        "后台接收" to "Background Receiving",
        "去设置" to "Open Settings",
        "已允许" to "Allowed",
        "后台运行已被系统限制，可能收不到文件 · 点按放行" to
            "Background running is restricted and may miss files · Tap to allow",
        "后台接收未关闭电池优化，锁屏后可能收不到 · 点按处理" to
            "Battery optimization is on and may block receiving when locked · Tap to fix",
        "检测到后台曾被系统冻结，点按查看保活设置" to
            "Background process was frozen by the system · Tap to review keep-alive settings",
        "后台接收与保活" to "Background Receiving & Keep-alive",
        "常驻通知只代表系统通知还在，不代表 App 进程没被冻结。完成下面设置后，锁屏或切到后台也能直接收到文件。" to
            "A persistent notification only means the notification is still shown, not that the app process is unfrozen. Complete the settings below to keep receiving with the screen off or in the background.",
        "关闭电池优化" to "Turn Off Battery Optimization",
        "应用智能省电（设为无限制）" to "App Battery Saver (set to No Restrictions)",
        "允许自启动" to "Allow Auto-start",
        "小米 / 红米提示：把「省电策略」设为「无限制」；再在最近任务里下拉 MoonDrop 卡片加锁，避免一键清理把服务清掉。" to
            "Xiaomi / Redmi tip: set Battery Saver to No restrictions, then pull down the MoonDrop card in Recents and lock it so Clean Up won't kill the service.",
        "后台保活自检" to "Background Keep-alive Self-check",
        "约每分钟通过系统闹钟短暂唤醒自检一次（休眠省电模式下由系统调度间隔）；若监听端口失效会自动重建，不长期持有唤醒锁。关闭电池优化仍是根本。" to
            "Wakes briefly via system alarm about once a minute (interval is scheduled by the system during deep sleep/battery saving) to verify and rebuild a broken listener. Holds no long-term wake lock; turning off battery optimization is still essential.",
        "精确闹钟唤醒（可选）" to "Exact Alarm Wake-up (Optional)",
        "去开启" to "Enable",
        "已允许精确闹钟" to "Exact alarms are allowed",
        "最近一次检测到后台冻结/长停顿：%s" to "Last background freeze/long stall detected: %s",
        "已按说明设置好，清除提醒" to "Settings completed, dismiss reminder",
        "未加入小米「无限制」后台名单，会被系统冻结 · 点按一键放行" to
            "Not in Xiaomi's unrestricted background list and will be frozen · Tap to fix",
        "一键加入小米「无限制」后台名单" to "Add to Xiaomi Unrestricted List (1-tap)",
        "已加入" to "Added",
        "一键开启" to "Enable (1-tap)",
        "手动查看原生省电策略" to "Open system battery saver settings",
        "小米 / 红米说明：澎湃OS 会把不在「无限制」名单（MILLET_NO_RESTRICT_APP）里的应用后台进程直接冻结，普通「关闭电池优化」按钮写不进这个名单。「一键开启」只需授权一次「修改系统设置」，加入后即使开着省电模式也能后台/锁屏接收。建议再开启自启动并在最近任务下拉卡片加锁。" to
            "Xiaomi / Redmi: HyperOS directly freezes background processes that are not in its Millet unrestricted list (MILLET_NO_RESTRICT_APP), and the standard battery-optimization dialog cannot add it. \"Enable (1-tap)\" asks once for Write system settings permission to add MoonDrop only; it then works in background and with screen off even in battery saver mode. Also enable auto-start and lock the card in Recents.",
        "未授予「修改系统设置」权限，可改用手动去设置" to
            "Modify system settings permission not granted; try manual settings",
        "已在小米「无限制」后台名单中" to "Already in Xiaomi's unrestricted background list",
        "授权一键加入小米无限制名单" to "Allow one-tap Xiaomi unrestricted whitelist",
        "澎湃OS 会把不在 Millet「无限制」名单里的应用后台进程直接冻结（即使常驻通知还在）。点击「去授权」开启 MoonDrop 的「修改系统设置」权限后返回，会自动把本应用加入该名单，不会修改任何其它设置。" to
            "HyperOS freezes background processes not in the Millet unrestricted list even while a foreground notification is showing. Tap \"Grant\" and enable Modify system settings for MoonDrop; returning here will add only MoonDrop to that list and change nothing else.",
        "去授权" to "Grant",
        "手动去设置" to "Set manually",
        "取消" to "Cancel",
        "已加入小米「无限制」后台名单" to "Added to Xiaomi's unrestricted background list",
        "写入失败，请改用手动去设置" to "Could not write setting; please use manual settings",
        "常驻通知在，只说明通知和端口注册还挂着，不代表 App 进程没被系统冻结。" +
            "小米 / 红米请把「省电策略」设为「无限制」、关闭电池优化、允许自启动并在最近任务加锁；" +
            "App 也会用系统闹钟定期短暂唤醒自检，自动修复失效的监听。" to
            "A persistent notification only shows that the notification and port registration remain, not that the app process is unfrozen. On Xiaomi / Redmi, set Battery Saver to No restrictions, turn off battery optimization, allow auto-start, and lock the app in Recents. MoonDrop also runs brief periodic system-alarm self-checks to repair broken listeners.",
        "连接详情" to "Connection",
        "存储位置与常见问题" to "Storage & Help",
        "后台接收，电池优化已关闭" to "Background Receiving, battery optimization is off",
        "后台接收，点按关闭电池优化" to "Background Receiving, tap to turn off battery optimization",
        "已允许后台接收" to "Background receiving is allowed",
        "请在系统设置中关闭 MoonDrop 的电池优化" to
            "Turn off battery optimization for MoonDrop in system settings",
        "尚未允许安装未知应用" to "Installing unknown apps is not allowed yet",

        // 接收状态
        "接收服务还在启动，请稍等" to "The receiving service is still starting. Please wait.",
        "未取得局域网地址，请确认已连接 Wi-Fi" to
            "No local network address. Make sure Wi-Fi is connected.",
        "广播已上线" to "Discoverable",
        "广播未确认，可改用扫描或手动填写 IP" to
            "Discovery not confirmed; try Scan Again or enter the IP manually",
        "已接收：%s" to "Received: %s",
        "已接收并存入相册：%s" to "Received and saved to Photos: %s",
        "接收失败" to "Receive Failed",
        "接收完成" to "Received",
        "接收确认" to "Receive request",
        "收文件时的通知" to "Notifications",
        "需要确认或已接收文件时提醒" to "Alerts when a transfer needs your OK or has finished",
        "App 不在前台时，有人发文件会弹出带「接收 / 拒绝」的通知，接收完成也会再提醒一次，点完成通知直接进传输记录。\n\n如果只在通知栏看到图标、没有横幅，去系统设置里给 MoonDrop 打开「横幅通知 / 悬浮通知」，并确认没开勿扰模式。" to
            "When MoonDrop is in the background, an incoming transfer pops a notification with Accept / Decline, " +
            "and a completion notification follows that opens straight to the transfer history.\n\n" +
            "If you only see a status-bar icon without a banner, allow banners/heads-up notifications for " +
            "MoonDrop in system settings and make sure Do Not Disturb is off.",

        // 本机 / 连接详情
        "重命名本机" to "Rename This Device",
        "例如 客厅的安卓机" to "e.g. Living room Android",
        "其他设备的 MoonDrop 列表里显示这个名字，最长 %d 个字符。" to
            "Other devices see this name in their MoonDrop list. Up to %d characters.",
        "保存" to "Save",
        "已改名为「%s」" to "Renamed to “%s”",
        "本机名称" to "Device Name",
        "监听端口" to "Listening Port",
        "局域网地址" to "Wi-Fi Address",
        "未连接 Wi-Fi" to "No Wi-Fi connection",
        "广播状态" to "Discovery Status",
        "已上线" to "Online",
        "失败" to "Failed",
        "未确认" to "Unconfirmed",
        "复制地址" to "Copy Address",
        "还没有局域网地址" to "No local network address yet",
        "已复制地址" to "Address copied",

        // 帮助
        "收到的文件放在哪" to "Where received files go",
        "普通文件保存在「下载 / 来自另一台Mac」。\n\n" +
            "开关开启时，图片和视频直接写入「Pictures / MoonDrop」或「Movies / MoonDrop」，" +
            "只保存一份，相册里不会出现重复。关闭开关后媒体留在下载目录，" +
            "可以在记录里点「⋯ → 存入相册」。" to
            "Regular files are saved in “Download / 来自另一台Mac”.\n\n" +
            "When the switch is on, photos and videos go straight to “Pictures / MoonDrop” or " +
            "“Movies / MoonDrop”, written once, so nothing is duplicated in Photos. With the " +
            "switch off, media stays in Downloads; use “⋯ → Save to Photos” in History.",
        "看不见设备怎么办" to "Can't see a device?",
        "确认双方都打开了 MoonDrop，并连在同一个 Wi-Fi。Android 设备必须同一 Wi-Fi；" +
            "附近的 Apple 设备即使连着别的网络，也会以「点对点」出现。\n\n" +
            "仍然看不见就扫描局域网，或手动填写对方的 IP 和端口 52345。" to
            "Make sure both sides have MoonDrop open on the same Wi-Fi. Android devices must share " +
            "the same Wi-Fi; nearby Apple devices still show up as “Peer-to-peer” even on another " +
            "network.\n\nIf it is still missing, scan the network or enter the other device's IP " +
            "and port 52345 manually.",
        "关于" to "About",
        "MoonDrop %s · 局域网直连，不经过云端。" to
            "MoonDrop %s · Same Wi-Fi direct, never via the cloud.",

        // 手动添加
        "手动添加设备" to "Add Device",
        "IP 地址，例如 192.168.1.20" to "IP address, e.g. 192.168.1.20",
        "端口" to "Port",
        "备注名（可选）" to "Label (optional)",
        "对端需运行 MoonDrop（Mac / iPhone / Android），并与本机在同一局域网。" to
            "The other device must run MoonDrop (Mac / iPhone / Android) on the same network.",
        "连接" to "Connect",
        "请填写 IP 地址" to "Enter an IP address",
        "已添加 %s" to "Added %s",
        "连不上 %s:%d，确认对端在运行且在同一局域网" to
            "Can't reach %s:%d. Make sure MoonDrop is running there on the same network.",
        "没有扫到设备，网络可能开了客户端隔离" to
            "No devices found. The network may have client isolation enabled.",
        "扫描到 %d 台设备" to "Found %d device(s)",

        // 设备列表与发送
        "点对点" to "Peer-to-peer",
        "局域网" to "Same Wi-Fi",
        "手动" to "Manual",
        "点对点直连" to "Peer-to-peer",
        "手动添加" to "Added manually",
        "0 台设备 · 发现后即可发送" to "0 devices · Send once a device appears",
        "%d 台设备，轻点即可发送" to "%d device(s) · Tap to send",
        "%s，%s:%d，点按发送文件" to "%s, %s:%d. Tap to send files",
        "发送到 %s，%s" to "Send to %s, %s",
        "此设备" to "This Device",
        "等待设备出现" to "Waiting for devices",
        "在另一台设备上打开 MoonDrop\n同一 Wi-Fi 下自动发现" to
            "Open MoonDrop on another device\nDevices on the same Wi-Fi appear automatically",
        "发送到 %s" to "Send to %s",
        "设备" to "Device",
        "从相册发送" to "Send from Photos",
        "正在传输，请稍候" to "Transfer in progress. Please wait.",
        "正在发送，完成后可选择新文件" to "Sending. Choose a new file when it finishes.",
        "连接设备后可选择文件或相册" to "Connect a device to choose files or photos",
        "选择文件，%s" to "Choose File, %s",
        "相册，%s" to "Photos, %s",
        "待发送 · %d 个文件" to "Pending · %d file(s)",
        "没有可发送的文件" to "No files to send",
        "读取失败：%s" to "Failed to read: %s",
        "没有可用设备" to "No devices available",
        "发送到哪台设备？" to "Send to which device?",

        // 传输状态
        "正在发送" to "Sending",
        "正在接收" to "Receiving",
        "准备发送…" to "Preparing…",
        "接收中…" to "Receiving…",
        "%s，已完成 %d%%" to "%s, %d%% done",
        "已发送 %d 个文件到 %s" to "Sent %d file(s) to %s",
        "发送完成" to "Sent",
        "发送失败：%s" to "Send Failed: %s",
        "发送失败" to "Send Failed",
        "取消发送" to "Cancel Sending",
        "取消接收" to "Cancel Receiving",
        "正在取消…" to "Canceling…",
        "已取消" to "Canceled",
        "已取消发送" to "Sending Canceled",
        "已取消接收" to "Receiving Canceled",
        "已取消接收：%s" to "Receiving Canceled: %s",
        "发送方已取消接收" to "Sender canceled",
        "发送方已取消接收：%s" to "Sender Canceled: %s",
        "发送方已取消" to "Sender canceled",
        "接收方已取消接收" to "The receiver canceled the transfer",
        "接收超时" to "Receive timed out",
        "文件不完整" to "File incomplete",
        "%s：%s" to "%s: %s",

        // 传输记录
        "传输记录" to "History",
        "清空" to "Clear",
        "已发送" to "Sent",
        "已接收" to "Received",
        "已发送 %d" to "Sent %d",
        "已接收 %d" to "Received %d",
        "删除全部" to "Delete All",
        "清空记录" to "Clear History",
        "还没有接收文件" to "No received files yet",
        "其他设备发来的文件会出现在这里" to "Files sent from other devices show up here",
        "刷新" to "Refresh",
        "还没有发送记录" to "No sent files yet",
        "发出的文件会按时间出现在这里" to "Files you send show up here by time",
        "%s · 已接收 · %s · %s" to "%s · Received · %s · %s",
        "%s · 已发送至 %s · %s · %s" to "%s · Sent to %s · %s · %s",
        "%d 个文件" to "%d files",
        "最近传输，%s，打开全部传输记录" to "Recent, %s. Open full history",
        "今天" to "Today",
        "昨天" to "Yesterday",
        "更多操作" to "More actions",
        "文件" to "File",
        "安装" to "Install",
        "打开" to "Open",
        "分享" to "Share",
        "存入相册" to "Save to Photos",
        "删除" to "Delete",
        "清空发送记录？" to "Clear sent history?",
        "只清列表，已经发出去的文件不受影响。" to
            "This only clears the list. Files already sent are unaffected.",
        "清空已接收？" to "Clear received files?",
        "「下载 / 来自另一台Mac」里的文件会被删除，无法恢复。已经存入系统相册的图片和视频会保留在相册里，只是从这个列表移除。" to
            "Files in “Download / 来自另一台Mac” will be deleted and cannot be recovered. Photos " +
            "and videos already in the system gallery stay there; they are only removed from " +
            "this list.",
        "没有可打开此文件的应用" to "No app can open this file",
        "文件不可用，可能已被移动或删除" to "File unavailable. It may have been moved or deleted.",

        // 安装 APK
        "需要安装权限" to "Install permission required",
        "系统默认禁止应用安装 APK。请在设置中允许 MoonDrop「安装未知应用」，返回后会自动继续安装。" to
            "Android blocks apps from installing APKs by default. Allow “Install unknown apps” " +
            "for MoonDrop, then come back to continue.",
        "安装包不可用，可能已被移动或删除" to
            "Install package unavailable. It may have been moved or deleted.",
        "没有可用的安装程序" to "No installer available",
        "请手动在系统设置中允许安装未知应用" to
            "Allow installing unknown apps in system settings",
        "分享文件" to "Share file",
        "删除文件？" to "Delete file?",
        "将删除「%s」的实际文件，无法恢复。" to "“%s” will be deleted permanently.",
        "它也会从系统相册中删除。" to "It will also be removed from Photos.",
        "已存入相册：%s" to "Saved to Photos: %s",
        "存入相册失败：%s" to "Save to Photos failed: %s",
        "未知错误" to "Unknown error",

        // 组件
        "关闭" to "Close",

        // 前台服务 / 通知
        "文件接收" to "File Receiving",
        "MoonDrop 正在接收文件" to "MoonDrop is receiving files",
        "等待局域网内的设备发送文件" to "Waiting for nearby devices to send files",
        "接收中 %d%% · %s" to "Receiving %d%% · %s",
        "监听端口 %d · 等待接收文件" to "Listening on port %d · Waiting for files",
        "注册失败：服务名已被占用（会自动换个名字重试）" to
            "Registration failed: name already in use (retrying with a new name)",
        "注册失败：参数不合法（服务名可能含不支持的字符）" to
            "Registration failed: invalid parameters (the name may contain unsupported characters)",
        "注册失败：系统内部错误" to "Registration failed: internal system error",
        "注册失败：超过系统上限" to "Registration failed: system limit reached",
        "注册失败：操作未在运行" to "Registration failed: operation not running",
        "注册失败：代码 %d" to "Registration failed: code %d",

        // 存储 / 传输错误（会显示在结果与提示里）
        "无法创建接收文件" to "Unable to create the received file",
        "无法写入接收文件" to "Unable to write the received file",
        "只有图片和视频能存入相册" to "Only photos and videos can be saved to Photos",
        "无法在相册目录创建文件" to "Unable to create a file in Photos",
        "无法读取已收到的文件" to "Unable to read the received file",
        "无法写入相册目录" to "Unable to write to Photos",
        "无法移除下载目录里的原件" to "Unable to remove the original from Downloads",
        "无法读取 %s" to "Unable to read %s",
        "「%s」读取不完整，请先保存到本机后再发送" to
            "“%s” was not fully read. Save it to this device first, then send again.",
        "无法连接对端" to "Unable to reach the device",
        "对方正在接收其它文件，请稍后重试" to "The other device is receiving other files. Try again shortly.",
        "%s（对方可能在后台或已离线，请在对方屏幕上打开 MoonDrop）" to
            "%s (the other device may be in the background or offline; open MoonDrop on its screen)"
    )
}
