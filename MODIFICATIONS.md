# 灵动岛 2.0 修改说明

基于 Boring Notch 2.7.3（https://github.com/TheBoredTeam/boring.notch，GPL-3.0）改版，个人自用，保留 LICENSE 与 THIRD_PARTY_LICENSES。
上游提交 b7611bbf32c627a3427408fc142486900d71a23f。

改动：
- 灵动岛胶囊样式（默认开）：收起胶囊+分离小圆律动、专辑靠右左侧留白、纯净模式、宽/高/距顶 0.5pt 可调；收起动画沿用上游临界阻尼不回弹。
- 默认开启：HUD 替代（音量/亮度）、inline HUD、百分比、歌词、切歌探出。
- 歌词三行模式（上/当前/下）。
- 小仪问候 / 天气（Open-Meteo，标注城市，默认佛山可改）/ 系统状态卡。
- 版本 2.0，显示名灵动岛，关闭 Sparkle 自动检查防覆盖改版。
- 选屏幕沿用上游多显示器设置；24 卡未全搬，如实说明。

---

# 2.1 改动（2026-12-30，目标：凡是媒体都要识别 + 音量动画不断）

基于 2.0（Boring Notch 2.7.3，上游提交 b7611bb）再改，2.0 的定制（胶囊/
分离小圆/三行歌词/小仪/天气/系统状态卡/版本号 2.0/显示名“灵动岛”）全部保留。

## 媒体识别：从“只看一个”改成“全都看”
- `boringNotch/MediaControllers/NowPlayingController.swift`
  - 原来只订阅 MediaRemote 选中的那一个客户端。新增每 2 秒轮询：对正在运行
    的常见播放器（Music、Spotify、Chrome、Safari、Edge、Brave、Arc、
    Firefox、IINA、VLC、网易云）逐个跑 `adapter get --bundle-id=<ID>`
    （新版 mediaremote-adapter，PR #42）。优先级：流在放 > 轮询在放（最新）> 流暂停有内容 > 轮询暂停（最新），故意让流优先，避免两个 App 同时放时岛上来回横跳。
  - 流断了 1 秒后自动重连；换播放器时第一帧按全量处理，不继承上一个播放器
    的歌名（借 power.notch 的修法）。
  - 胜出者换歌且没封面时，单独跑一次带封面的 `get` 补抓。
  - 控制（播放/暂停/切歌）仍只能发给被系统选中的客户端：胜出者不是被选中
    客户端时，Music/Spotify 走 AppleScript，别的 App 按了没反应（上游
    PR #43 因不安全被撤回，不要假装能控）。
  - CoreAudio 兜底：默认输出设备持续出声超过 1 秒，但 MediaRemote 谁都
    没上报时，显示“正在播放”+前台 App 图标，不编歌名/封面。
- `boringNotch/MediaControllers/NetEaseMusicController.swift`（新增）+
  `boringNotch/MediaControllers/NetEaseMusicLibrary.swift`（新增）
  - 网易云专属控制器，做法参考 power.notch（GPL-3.0，源头 lyrimuse）。
    实时状态仍走 MediaRemote；只在上报了歌名但没封面时，读网易云本地
    播放列表/数据库精确匹配歌曲 ID 再补封面（同名多首绝不瞎猜）。
  - 边界：只支持网易云 mac 原生客户端；完全不上报时也拿不到状态；不支持
    收藏/应用内音量/随机/循环；别的 App 接管后停控。
  - 接线：`models/Constants.swift` 增加 `MediaControllerType.netEase`；
    `managers/MusicManager.swift` 的 `createController(for:)` 增加分支；
    `components/Onboarding/MusicControllerSelectionView.swift` 增加说明。
    设置里的媒体源列表是 `allCases`，会自动出现“NetEase Music”。

## 音量 HUD：动画不断
- `boringNotch/BoringViewCoordinator.swift` 的 `toggleSneakPeek`：显隐/
  类型变化走 `withAnimation(.smooth)`，数值变化走 `.linear(0.08)`。
  原来整包在弹簧动画里，连按时每次按键都把展开动画重播一遍。
  收起时只关 `show`，不再把 type 改成 `.music`（半路再按音量会闪）。
  隐藏计时仍是最后一次按键后 1.5 秒（didSet 自动续）。
- `boringNotch/managers/VolumeManager.swift`：
  - `pendingTarget` 串行化：连按时以未落盘的目标值为基准累加，不再每次
    重读硬件；HUD 立即显示目标值；CoreAudio 回读只在与目标值差半格以上
    且稳定 150ms 后才采纳。
  - 回读只读上次写成功的声道，不再 5 个声道取平均。
  - 删掉没人用的 `visibleDuration` / `shouldShowOverlay`。
  - 按住音量键不放：macOS 会重复发 key-down 事件，走同一条路，不用另加计时器（真机待验证）。

## 云端构建
- 新增 `.github/workflows/cloud-build.yml`（workflow_dispatch，不用 secrets）：
  构建时从上游 mediaremote-adapter（固定提交
  9e9dcbe4f05e322a35e818c256b3e960c3a74f28）重新编 framework/.pl/test
  client 替换包里旧的（旧版不支持 `get --bundle-id`）；
  `ONLY_ACTIVE_ARCH=NO` 编 Universal 包；ad-hoc 签名；产出 zip（必有）
  和 DMG（尽力）。详见工作区根目录的 README.md。
