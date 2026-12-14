# SnipSpot

一个跑在 Apple Silicon Mac 上的截图 + 贴图小工具。菜单栏常驻，F1 截屏、F3 贴图，纯 Swift + AppKit + ScreenCaptureKit 手写，没有第三方依赖，代码全在仓库里。

它的**交互习惯**参考了 Windows 上的开源项目 [sniplite](https://github.com/MrTangLuyao/sniplite)：F1 截屏、F3 贴图、选区出来就带着工具栏。但两个程序没有共享一行代码，原因见下。

## 为什么不是"移植"

sniplite 的 `src/*.S` 是约 87 万字节的 x86-64 汇编，`build.bat` 用 `-nostdlib -e start` 直接链接 `kernel32 / user32 / gdi32 / dwmapi / imm32`，截图、覆盖层绘制全部走 Win32 GDI/DWM。macOS 上没有这些 API，ARM64 也不认这段汇编，所以"编一个 Mac 版出来"这件事在原仓库里不存在。

SnipSpot 是按同一套操作手感重写的 macOS 版本：截图走 ScreenCaptureKit，覆盖层、标注、贴图窗口全部是 AppKit。

## 功能

菜单栏托盘菜单（快捷键按原版布局）：

| 菜单项 | 快捷键 | 行为 |
| --- | --- | --- |
| 截屏 | `F1` | 进入框选，出标注工具栏 |
| 截屏并自动复制 | `⌘F1` | 框选后一松手直接进剪贴板，不弹工具栏 |
| 自定义截屏 | `⇧F1` | 鼠标所在那块屏整屏存 PNG 到「图片」 |
| 贴图 | `F3` | 剪贴板里的图片 / 文字贴到屏幕最上层 |
| 隐藏/显示所有贴图 | `⇧F3` | 一键收起或放出全部贴图 |
| 切换到另一贴图组 | `⌘F3` | 贴图分两组，切组只显示当前组 |
| 清空截屏历史 | — | 删除 history 目录里的 PNG |
| 禁用快捷键 | — | 勾选后释放全部全局热键 |

另有备用键 `⌥⇧S`（截屏）、`⌥⇧P`（贴图），防止 F 键被系统占走。

截图界面里：

| 操作 | 键 |
| --- | --- |
| 退出 | `Esc` |
| 全屏 | 双击 |
| 复制 | `Enter` / `⌘C` |
| 保存 PNG | `⌘S` |
| 贴图 | `⌘T` / `⌘P` |
| 撤销上一笔 | `⌘Z` |
| 切换工具 | `1`–`6` |

- 拖动框选时鼠标旁有放大镜：8 倍放大、像素坐标、hex 取色。
- 选区下方工具栏：矩形 / 椭圆 / 箭头 / 画笔 / 文字 / 马赛克 + 6 色 + 撤销 / 复制 / 保存 / 贴图 / 关闭。
- 贴图窗口：拖动移动、滚轮缩放、`Esc` 关闭、右键复制 / 保存 / 关闭。
- 每次出图都会在 `~/Library/Application Support/SnipSpot/history` 留一份 PNG，最多 50 张。

## 安装

需要 macOS 14 以上、Apple Silicon、Xcode 命令行工具（`xcode-select --install`）。

```bash
git clone https://github.com/MufuDe/SnipSpot.git
cd SnipSpot
./build.sh                                 # 产出 SnipSpot.app
cp -R SnipSpot.app /Applications/SnipSpot.app
open /Applications/SnipSpot.app
```

装到 `/Applications` 后不要挪位置，权限和签名都认这个路径。

## 权限

第一次用要开两项，都在「系统设置 → 隐私与安全性」里：

1. **屏幕录制**：必须。没开的话按 F1 只会弹提示。
2. **辅助功能**：建议开。开了之后快捷键走事件捕获通道，`Fn+F1` 这种没有修饰键的 F 键也能收到，反应也更快；不开会退回 Carbon 热键，功能仍在，但无修饰键的 F 键可能被系统亮度、调度中心吃掉。

### F1 按了没反应？

F1、F2、F3 出厂是亮度、调度中心键，按下不会作为普通按键发给程序。两个办法：

- 按住 `Fn` 再按，即 `Fn+F1`、`Fn+F3`；
- 或者菜单里点「把 F1/F3 设为标准功能键…」，一键打开系统的 `com.apple.keyboard.fnState`，之后 F1/F3 直接可用（代价是调亮度要按 `Fn+F1`）。

如果怎么按都没动静，菜单里「快捷键诊断…」会列出当前通道、已注册的键、两项权限状态和日志路径。

## 签名说明

没有 Apple 开发者账号也能让权限稳定下来：`./make-signing-cert.sh` 会在本机生成一张自签名代码签名证书（`CN=SnipSpot Local Signing`）并导进登录钥匙串，`build.sh` 自动用它签名。

这样 TCC 的授权绑定的是证书而不是二进制哈希，之后改代码重编译、重新安装都不用再授权一次。

> 自签名证书只在你自己这台机器上有意义；别人克隆这个仓库编译会走 ad-hoc 签名，各自授权一次即可。

## 代码结构

```
Sources/
  main.swift               AppDelegate、托盘菜单、启动参数
  HotKey.swift             全局快捷键（辅助功能事件捕获 + Carbon 兜底）、事件日志
  Capture.swift            截图能力：SCScreenshotManager / CGDisplayCreateImage、权限
  CaptureController.swift  覆盖层生命周期、快速截屏、自测
  OverlayView.swift        选区覆盖层、放大镜、标注工具栏
  Annotation.swift         标注模型与绘制
  Pin.swift                贴图窗口、贴图组
  History.swift            截屏历史（PNG，最多 50 张）
assets/icon-1024.png       图标源图
```

调试用启动参数：`--demo` `--demo-edit` `--selftest` `--test-flow` `--dump-menu` `--quit-after N`；环境变量 `SNIPSPOT_TRACE=1` 会把收到的每个按键写进日志。

## 更新记录

### 1.2.0（2026-12-14）
- 新增：选中贴图后按空格，贴图原位还原成可编辑状态，重新弹出标注工具栏；改完点工具栏的贴图按钮就更新原贴图（位置不变，尺寸跟着裁剪走）。
- 新增：尺寸标签右侧加了比例按钮，可一键重裁为 原始比例 / 自由格式 / 正方形 / 墙纸 / 9:16 / 4:5 / 5:7 / 3:4 / 3:5 / 2:3，统一以选区左上角为锚点缩放。
- 新增：双击尺寸标签可直接输入像素尺寸（如 `800 × 600`），同样以左上角为起点，超出画面会自动夹到边界内。
- 贴图选中时显示高亮描边，失去焦点自动取消选中。

### 1.1.3（2026-12-14）
- 修复：贴图不再跑到屏幕别处，而是精确落在刚才框选的原位置（把覆盖层的左上原点坐标换算成屏幕左下原点坐标再开窗）。
- 新增：双击贴图即可关闭；第一次贴图时用气泡提示"双击贴图可关闭 · 右键有更多操作"。
- 新增：托盘菜单"显示屏幕提示"开关（勾选＝开启），一键关掉所有屏上提示：首次使用说明、复制/保存成功气泡、截图界面的操作提示条。设置会记住。

### 1.1.2（2026-12-11）
- 修复：截图发虚——按屏幕物理像素（point × 缩放比）向 ScreenCaptureKit 明确请求尺寸，并关闭自动缩放填充；Retina 下 1:1 取到 3024×1964 原始像素。
- 修复：覆盖层预览与真实屏幕错位/重影——NSImage 在翻转坐标系里的绘制改为显式变换矩阵（新增 ImageDraw.swift），背景、放大镜、工具栏图标、马赛克源图、贴图统一走同一套正确绘制。
- 修复：导出的截图与贴图上下颠倒——导出上下文按"缩放→平移到目标矩形→翻转→平移到选区原点"的顺序设置，与选区坐标一致。
- 修复：贴图右键关闭时整个应用崩溃——窗口不再在关闭时被自动释放（isReleasedWhenClosed = false），并禁用自动/突发终止；新增 `--stress` 自测，自动开关覆盖层与贴图 6 轮无崩溃。

**1.1.1**

- 修截图预览上下颠倒、和真实屏幕错位（`respectFlipped` 在 flipped 上下文里反过来，改用显式 CTM 绘制）。
- 修导出 / 贴图内容倒置：导出上下文补上真正的 CTM 翻转。
- 修截图发虚：ScreenCaptureKit 不指定尺寸时默认按 1920×1080 输出，改成按物理像素（点尺寸 × backingScaleFactor）抓。
- 修关闭贴图窗口时进程崩溃（`isReleasedWhenClosed` 导致的 over-release），顺带关掉系统自动终止。

**1.1.0**：首个公开版本。

## 已知限制

- 只做了 arm64、macOS 14+，没有 Intel 和 Universal 构建。
- 贴图固定两组，没有组管理界面。
- 「自定义截屏」固定存 `~/Pictures`，没有首选项面板改目录和文件名格式。
- 没上架、没公证，第一次打开要在「隐私与安全性」里手动放行。

## 致谢

交互设计参考 [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite)（MIT）。这是一个独立的 macOS 实现，不复用其代码。

## 许可证

MIT，见 [LICENSE](LICENSE)。