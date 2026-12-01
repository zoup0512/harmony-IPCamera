# Android → Harmony 功能差距清单

**整理日期：** 2026-11-29 · **依据：** [compare.md](compare.md) 各行状态与「全量真机对照（2026-11-29）」记录 · 行号对应 compare.md 编号

**口径：** ✅ 已实现；🟡 有条件/部分实现；❌ 未实现；**🔒 平台限制** 表示在项目目标版本（HarmonyOS 6.1.1 / API 24）上，普通第三方手机应用无法通过公开接口复现所注明的 Android 行为。限制只针对该行为，不代表整项功能都不可用。

## 一、完全未实现（❌ + 🔒 平台限制）

| 编号 | 功能 | 原因 |
|---|---|---|
| #59 | 开机自动启动 | Harmony 订阅 `BOOT_COMPLETED` 需要系统应用权限 `RECEIVER_STARTUP_COMPLETED`，普通应用不能监听开机广播拉起页面；Android 参考项目（targetSdk 28）的 `BootReceiver` 也只是尝试打开 Activity。服务页仅查询系统自启状态 |

## 二、受平台限制只能部分实现（🔒）

| 编号 | 功能 | 差距 |
|---|---|---|
| #37 | 录像写入任意外部目录 | Android 可授权目录树供后续持续写入；Harmony API 24 手机不能授权任意目录树。录像先在沙箱完成，再单文件导出，或经系统 DOWNLOAD 选择器授权后复制到应用专属下载目录。冲突、撤权或提供方不支持时保留原件 |

## 三、有条件实现——代码在但有明确限制（🟡）

### 摄像头/编码

- **#4 双摄三布局**：只对 CameraKit 报告支持的前后摄 NORMAL_VIDEO 并发组合提供画中画/左右/上下合成。2026-11-29 真机对照：JUY-AL50（1280×720 与 640×480 两档）与 P20 Pro（仅前后置单镜头组合，无 LOGICAL_MULTI_CAMERA 物理镜头组）均枚举不到可用并发组合，双摄入口被正确隐藏，合成路径尚无真机证据。
- **#11 旋转方向**：固定 0/90/180/270° 与镜像已真机验证生效（OSD 不随像素旋转），但设置在下次启动相机时应用，录像中不随设备旋转动态重配。

### 推流/网络

- **#22 RTMPS**：仅发布方向，不支持 RTMPS 拉流；系统 TLS 验证信任链并精确匹配 URL 的 DNS/IP SAN，证书不符不发送流密钥、不回退明文。2026-12-01 真机（JUY-AL50）已完成真实 RTMPS 发布：服务端放行 1936 后，`rtmps://live.razor123.site:1936/live/` 完成 TLS 1.3、Let's Encrypt 证书/SAN 校验和 RTMP 发布，App 显示“正在推流”，SRS 侧 HTTPS FLV/HLS 均可用。必须显式写 `:1936`；同域不带端口的 `rtmps://live.razor123.site/live/` 默认走 443（Caddy HTTPS），RTMP 握手收到 HTTP 400。RTMPS 仍不支持拉流，证书不符不发送流密钥、不回退明文。
- **#33 UPnP/mDNS**：mDNS 按实际监听端口注册/撤销，默认关闭；IGDv2 仅受管构建且需签包前预审的单网关配置，标准包没有预置信任配置，普通家用路由器不会自动映射。公网访问推荐 VPN。

### ONVIF

- **#50 账号登录/Profile 选择**：仅支持明确的本地 IPv4，非回环需可信 HTTPS；WS-Security UsernameToken PasswordDigest；不跨源转交凭据。
- **#51 修改远端编码参数**：支持的 Media1 编码族和可改项以设备实际返回为准；用户确认才提交单台设备，不切换编码族，不自动重发写操作。

### 观看端

- **#53 RTSP 播放**：H.264 与 H.265 Main（8 位 4:2:0）；不支持 RTSPS、组播、HEVC Main10；显式 UDP 单播仅视频（无 AAC）；Digest 等同源挑战才回应，失败不降级。
- **#54 RTMP/FLV/HLS 播放**：经典 RTMP v3 仅 AVC+AAC-LC；不支持 RTMPS 拉流、增强 HEVC-FLV、带凭据或查询串的 HLS；受保护 FLV 仅同源加载器发 Basic，不跟随重定向。2026-12-01 真机：HTTPS HTTP-FLV 在 JUY-AL50 与 Android CDY-AN90 均出画。Android ijkplayer 可播放 SRS HTTPS HLS。修复推流音频后，JUY-AL50 的 AVPlayer 已能反拉带麦的 RTMPS 推流源并持续出画。关麦时当前 SRS 仍在 HLS 切片中通告空 AAC 轨，Harmony 播放失败。另修复 API 24 真机 AVPlayer 兼容问题：`createMediaSourceWithUrl` 需显式传空 headers Map，且 `setMediaSource/prepare/play` 可能返回 undefined，不能直接 `.catch`。
- **#56 画中画**：仅系统支持迁移的 XComponent（RTSP/RTMP/HLS/FLV）可由用户主动入画中画；MJPEG 的 Image 不伪装成可迁移 Surface。真机窗口恢复/抢占待验。

### 应用层

- **#60 后台/息屏**：成功开麦后申请录音连续任务，但不授予后台相机权限（`CAMERA_BACKGROUND` 为系统权限），也不保障仅开 RTSP/RTMP 时的持续推流。Android 参考项目在息屏时跳过主动停服、亮屏切后台清理资源——两端都不能据此认定无条件常驻。
- **#62 中英文资源化**：设备、服务设置、播放器、回放、推流地址和发现入口已资源化；SDK 原始错误、部分诊断日志及新页面的完整语言/排版仍需检查。

## 四、已实现但真机未闭环（待验证项）

- **#26** `/audio.opus`：已接通，能否启动取决于设备 Opus 编码能力（真机未测）。
- **#28** 对讲：实际出声待真机；2026-11-29 发现 PC ffmpeg 生成的标准 M4A 被拒（400），ADTS 通过——需用 Android 真机实际录音复核是否只认 Android 封装。
- **#30** `/sizeN`：HTTP 回环与相机替身测试通过，实际设备换档后的画面待真机。
- **#32** IPv6：IPv4/IPv6 双栈监听已实现，真机未验证。
- **#44/#45/#46** SMTP 未向真实邮箱投递、FTP 未连真实服务器、OneDrive 未用真实账号联调（外部服务按约定用授权测试账号单独验收）。
- **Harmony 观看端 → Android（Digest）**：Basic 遇 Digest 质询明确拒绝且不降级、Digest 缺凭据有明确报错（符合 #53 设计）；跨设备实际出画因 EMUI 输入自动化受阻，待人工复核。

## 五、其余已实现项

其余 40+ 项为 ✅（本机采集、编码、RTSP/HTTP/FLV 服务、认证、录像/分段/归档、移动侦测、OSD 全套、设备管理、扫码、发现、设置持久化、自动服务/推流、屏幕常亮等），其中大部分已在 2026-11-29 真机对照中实际验证；已验证明细见 [compare.md 的全量对照记录](compare.md)。

> 注：2026-11-29 已修复 JUY-AL50 真机上 `/getsnapshot` 落盘失败（`linkat` EACCES → 改用 `RENAME_NOREPLACE` 原子改名），#31 恢复 ✅。


## 六、2026-12-01 RTMPS / HTTPS 推拉流真机验证

**环境：** HarmonyOS 真机 JUY-AL50（应用目标 API 24，设备报告 API 26）；Android 真机 HONOR CDY-AN90（Android 10，参考应用 28.1.7）；服务端 `live.razor123.site`（124.220.35.87，SRS 5.0.195 + Caddy/nginx）。

| 项目 | 结果 | 证据/说明 |
|---|---|---|
| RTMPS 发布（`rtmps://live.razor123.site:1936/live/`） | ✅ 真机已闭环 | 服务端放行 1936 后：TLS 1.3 + Let's Encrypt SAN、RTMP S0=3、App“正在推流”；SRS HTTPS FLV 200/HLS 200。 |
| RTMPS（无端口/443） | ❌ | `rtmps://live.razor123.site/live/` 默认 443，是 Caddy HTTPS；RTMP C0/C1 收到 `HTTP/1.1 400`。 |
| RTMP 发布（同密钥，`rtmp://live.razor123.site/live/`） | ✅ | SRS 1935 接收；作为对照/备用源。 |
| HTTPS HTTP-FLV 拉流 | ✅ Harmony + Android（含 RTMPS 推流源） | `https://live.razor123.site/live/livestream.flv`；两台真机均出画，含从上述 RTMPS 推流源反拉（OSD 15:00 截图）。 |
| 开麦后 RTMPS 发布 | ✅ JUY-AL50 | 先开麦再推流。SRS 新生成的 10 秒 HTTPS HLS 切片有 470 个 48 kHz 单声道 AAC-LC 包和 300 个 H.264 视频包，FFmpeg 成功解出 PCM 和视频首帧。再推一次测得麦克风音频 RMS 为 −37.22 dBFS。 |
| HTTPS HLS 拉流（带麦） | ✅ Harmony | JUY-AL50 持续发布时用应用内 AVPlayer 反拉同一来源，显示“正在播放 · HLS”，间隔 2 秒的采样确认视频画面更新。 |
| HTTPS HLS 拉流（关麦） | ✅ Android 既有验证，❌ 当前 SRS + Harmony | 关麦后重新发布，播放列表更新至序号 990。新切片有 300 个 H.264 包和 0 个 AAC 包，但 TS 节目映射表仍列出 AAC（PID 257），JUY-AL50 的 AVPlayer 再次报 `5400106 / AUD_DEC_ERR`。 |
| 本地 HTTP HLS 对照（纯视频） | ✅ Harmony | 同一台 JUY-AL50 用应用内 AVPlayer 播放由修复版发布器输出转封装的纯视频样本，节目映射表仅列 H.264。播放器取回全部 4 个 TS 切片并正常播完。 |

**结论/待办：**

1. RTMPS 真机发布已在显式 `:1936` 端口闭环（TLS/证书/SAN、发布、HTTPS 反拉均通过）；无端口的 443 地址不可用，客户端不降级明文。RTMPS 拉流仍未支持。
2. 推流端只在首个有效音频帧入队时声明 AAC，并按实际 ADTS 参数发送解码配置。SRS 5 的 HLS 复用器独立选择默认音频编码，默认值为 `aac`。本机在官方 SRS 5.0.195 上实测，将 vhost 的 `hls` 块设为 `hls_acodec an;` 后，用新流名关麦发布，6 个切片的节目映射表都只列 H.264；用新流名带麦发布，SRS 收到 AAC 后正确加入音轨。带麦停推后立即复用同一流名关麦重推，SRS 会沿用上一会话的 AAC 声明。部署时应在配置生效后以新流名验收纯视频。线上 SRS 配置未改。[SRS 5 配置](https://github.com/ossrs/srs/blob/5.0release/trunk/conf/full.conf) · [HLS 复用器](https://github.com/ossrs/srs/blob/5.0release/trunk/src/app/srs_app_hls.cpp)
3. 本次为让 HTTPS FLV 在 API 24 真机出画，修复了 `Player.ets`：`createMediaSourceWithUrl(url, {})` 与 `setMediaSource/prepare/play` 返回值保护；该修复随本次提交一并入库。
4. 早期验证曾因签名配置与 p12 不匹配而使用手动签名。此次音频修复包已通过 DevEco CLI 的 `assembleHap` 和 `SignHap`，并在 JUY-AL50 上完成覆盖安装。
