# dsh-cua-monitor

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

给 DSH 的 Computer Use 加一个「像 Codex 一样」的后台悬浮窗：agent 在后台干活时，
屏幕角落浮出一个小窗，实时显示**整块屏幕**（默认，跨应用的任务也不会丢画面）或者单个窗口，
并把鼠标指针和点击涟漪画在上面。用户在其它 app 里正常打字、点鼠标，不受任何影响。

## 安装

```sh
# 用 DSH 的插件管理器装这个包（路径换成你的 checkout）
plugin_manager action=install_bundle target=/Users/cc/dsh-plugins/dsh-cua-monitor
plugin_manager action=set_bundle target=dsh-cua-monitor enabled=true
```

**app 不用手动装。** 插件第一次启动时会发现本机没有 helper，自动从 GitHub Release 下载
`DSH CUA Monitor.app`（约 290 KB）并解压到：

```
~/Library/Application Support/DSH CUA Monitor/App/DSH CUA Monitor.app
```

- 查状态：`cua_monitor action=install`（返回路径、版本、是否最新）
- 强制重下：`cua_monitor action=install reinstall=true`
- 想自己编译：`npm run build`，产物在 `dist/`，插件会优先用本地构建（开发用）
- 换下载源：配置 `downloadUrl`，或环境变量 `DSH_CUA_MONITOR_URL`
- 非 macOS 平台会直接跳过，`cua` 原样工作
- 插件版本比已装的 app 新时会自动更新（`~/Library/Application Support/DSH CUA Monitor/App/.version`）

解压后会用 `codesign --verify --deep --strict` 校验签名再安装，避免装上一个签名坏掉、
之后报成"权限不对"的包。

### 第一次运行：只给一次录屏权限

```
系统设置 → 隐私与安全性 → 录屏与系统录音 → 勾选「DSH CUA Monitor」
```

app 用固定签名身份（Apple Development 证书，`com.local.dsh-cua-monitor`），**升级 app
不会让这个授权失效**；如果哪次授权没生效，菜单栏图标里有「重试录制」，或者重启一次 DSH。

安装包如果是从浏览器下载的 zip，解压后第一次启动可能被 Gatekeeper 拦；用插件的自动下载
走的是 Node 的 HTTP 请求，不带 quarantine 标记，不会有这个弹窗。

## 它怎么工作

```
Agent 调 cua ──► DSH tools/pre-execute ──► 插件：开悬浮窗 + 转发指针预移动
             └─► DSH tools/post-execute ──► 插件：缓存窗口几何 + 画点击涟漪
                                                    │  AF_UNIX（一行一个 JSON）
                                                    ▼
                                     DSH CUA Monitor.app（独立进程）
                                     ScreenCaptureKit 抓窗口 / 整屏 → 面板显示
```

- **默认镜像整块屏幕**：一个会话一个「整屏」面板，标题 `CUA · 整屏 — 会话`，agent 在哪个
  应用里操作都看得到，桌面、Dock、菜单栏也在画面里。面板自己会被排除在抓取之外
  （`excludingApplications`），不会镜像出无限递归。
- **只要单个窗口**：插件配置 `mode: "window"` 恢复旧行为，一个会话 × 一个窗口一个面板，
  标题 `CUA · 应用名 — 会话`。两种模式都遵循同一个会话只显示一份的原则，互不干扰。
- **多显示器**：目前只镜像主屏（`CGMainDisplayID`），副屏上的动作指针会落在主屏边缘。
- **不抢焦点**：helper 是 `LSUIElement`（无 Dock 图标）+ `NSPanel.nonactivatingPanel`，
  用 `open -g` 启动，永远不会成为前台应用。
- **默认省性能**：新面板 320×200、5 fps，抓帧像素按需（宽 × 2，480–3840）；只是瞟一眼的话
  这点开销可以忽略。帧率用标题栏右侧下拉框改，5 / 10 / 15 / 24 / 30 fps，改完立即生效。
- **指针可见**：Computer Use 是「后台操作」，系统真指针不动，所以指针是插件按动作坐标
  画出来的合成箭头；点击时有一圈蓝色涟漪。截图类动作会缓存 `pixelWidth/pixelHeight/bounds`，
  因此截图坐标能精确归一化；`details: true` 的可访问性树里带 `bounds=[x,y,w,h]` 的元素，
  按元素点击也能定位到元素中心。
- **关掉就不再弹**：手动关掉某个面板后，同一会话里该窗口不再自动弹出，除非显式
  `cua_monitor open`。
- **自由缩放**：拖任意边角改大小，任意长宽比，最小 260×180；画面等比缩放并留黑边，
  窗口再大也不会超过当前屏幕。缩放后按面板自己的设备像素重新取帧（`宽 × 缩放倍数`，
  480–3840），所以放大窗口文字依然锐利，而不是把一张小图拉大。
- **不会跑到屏幕外**：上一次的位置恢复时会被拉回当前屏幕可视区，拖到屏幕外的面板
  下次打开还能抓住边角。
- **卷帘收起**：点黄色按钮（或 Cmd-M）把面板收成一条标题栏，帧率下拉框还在，再点一次
  展开；收起期间停止抓帧、不占 CPU。菜单栏图标的「展开全部面板」可以一键找回。
- **记住位置**：每个窗口的面板尺寸和位置写进
  `~/Library/Application Support/DSH CUA Monitor/window-frames.json`，下次同一窗口
  打开时原位复原（屏幕拔掉等失效情况会自动回落默认位置）。

## 需要的一次性授权

macOS 的「屏幕录制」权限只能由用户点：

**系统设置 → 隐私与安全性 → 屏幕录制 → 勾选 `DSH CUA Monitor`**

没授权时面板仍会出现，但内容区显示
`无法捕获窗口：用户拒绝了应用程序、窗口、显示器捕捉的 TCC`。
授权后重新执行一次 Computer Use 动作即可（helper 检测到授权会自己重连，无需重启 DSH）。
`cua_monitor action=permission` 可以随时查当前状态。

只需要这一个权限：抓帧走 `SCScreenshotManager` 单次截图，不需要
「绕过窗口选择器」那条额外授权（`SCStream` 才需要，且被拒后系统不再弹窗、只会永远黑屏）。

## 配置

在 bundle 的 `cordis.patch.yml` 里给 `dsh-cua-monitor` 传配置（都可省略）：

| 键 | 默认 | 作用 |
| --- | --- | --- |
| `mode` | `display` | `display` 镜像整屏；`window` 恢复「一个窗口一个面板」 |
| `fps` | `5` | 新面板的初始帧率（5 / 10 / 15 / 24 / 30） |
| `maxMonitors` | `12` | 同时存在的面板上限，超出时关最久没动过的 |
| `appPath` | 自动 | 指定 helper app 路径（开发时指向 `dist/`） |
| `downloadUrl` | GitHub Release | 换下载源 |
| `verbose` | `false` | 往 stderr 打调试日志 |

## 工具 `cua_monitor`

| action | 作用 |
| --- | --- |
| `status` | 列出所有悬浮窗（mid / windowId / fps / 标题）与 Screen Recording 状态 |
| `open` | 手动打开面板：`windowId=N` 看那个窗口，或 `display=true` 看整屏（`session` 可选） |
| `close` | 关掉某窗口（或 `display=true` 的整屏）面板 |
| `close_all` | 全部关掉 |
| `set_fps` | 改某个面板（或全局默认）帧率，配 `display=true` 作用于整屏面板 |
| `permission` | 查授权；未授权时会拉起系统设置 |
| `launch` | 只启动 helper，不开面板 |

面板自己也能关（左上角红点）、拖（拖标题栏或背景）、缩放（拖边角），
帧率下拉框在标题栏右侧。

## 结构

```
index.js             插件入口：hooks + cua_monitor 工具
lib/bridge.js        AF_UNIX 客户端（按需 `open -g` 拉起 helper，断线重连）
lib/state.js         会话/窗口账本、坐标归一化、面板生命周期
native/Sources/      Swift 源码（AppKit + ScreenCaptureKit）
native/build.sh      swiftc 构建 → dist/DSH CUA Monitor.app（固定证书签名）
dist/                构建产物，插件默认从这里启动 helper
```

## 已知边界

- 只支持 macOS（依赖 ScreenCaptureKit / CGWindowList / NSPanel）。
- 画面是该窗口的实时快照，不是光标下的真实系统指针；指针位置来自 agent 的动作参数，
  没有坐标信息的脚本化动作只能显示动作名。
- 抓帧是定时单次截图（`SCScreenshotManager`）+ 图层刷新，不是视频流；
  实测 1440pt 宽窗口在 15 fps 档位能跑到 ~14.3 fps，5 / 10 档毫无压力。
  帧率档位是上限，抓不动时会自动降频而不是排队。
- **屏幕休眠 / 锁屏 / 窗口换 Space 时抓不到帧**，这是 macOS 的行为；面板会显示「画面暂停，
  正在重试」并每 2 秒自己重试，唤醒后同一块面板直接恢复（实测 87 帧续上，不需要重开）。
- 打包好的 app 用维护者的 Apple Development 证书签名（固定身份，升级不掉权限），没有做
  Apple 公证；因为插件的下载走 Node 而不是浏览器，不会带 quarantine 标记，正常不会被拦。
- 重建 helper 用固定签名身份（`DSH_CUA_SIGN_ID`，默认取钥匙串里的 Apple Development 证书），
  所以重新构建不会让已授权的开关失效；只有换了证书才需要重新勾选。
- 多会话会级联排布（每个新面板向右下错开 34pt），拖动后位置不会被下次动作重置。
- helper 崩溃或被杀不影响 `cua`：插件侧所有 IPC 都是 fire-and-forget，失败静默。