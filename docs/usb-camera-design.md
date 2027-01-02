# HarmonyOS IPCamera 外接 USB 摄像头设计

设计基线 `f5ab7d3` · 目标 HarmonyOS 6.1.1 / API 24 · 手机、平板、二合一设备

## 服务端入口和实测进度

在「打开 IP 摄像头服务器」点顶部镜头名称，或从「服务端设置 → 相机 → 镜头」打开同一个选择面板。接入 USB 时仅提示，选定设备后再授权。初次出画为本机试看。服务停止时可点「使用此镜头」，稍后点「启动并共享」。服务运行时需点「切换并共享」。修改 USB 分辨率、旋转或镜像后会重新试看。退出或拔出后再次使用 USB 需主动选定设备。

JUY-AL50 与 GENERAL - UVC 已验证正式镜头选择、取消、再次试看和本机预览。回环测试包通过服务端入口验证了共享前无可解码的 USB 画面、共享后 H.264 可播放、旋转 90° 后编码宽高从 640×480 变为 480×640。拔线时的录像封口结果和重插确认流程已做主机模拟测试，仍需真机拔插验证。

## 独立诊断

在**打开 IP 摄像头服务器 → 右上角更多操作 → 测试画面与服务日志 → USB 摄像头诊断**可独立试采集。测试前先停止本机服务和本机试看。诊断使用手机回环端口 18556，离开面板、切入后台或点击「停止测试」会结束采集。

JUY-AL50（API 26）已覆盖安装签名调试包。未接外设时，CameraService 报告两颗内置镜头，诊断页报告零台 USB 视频设备。彩条从手机编码，经 RTSP/TCP 和无线 HDC 转发至电脑，由 FFmpeg 解码。两轮各 10 秒，分别解出 151 帧和 134 帧，手机首个带参数集的关键帧分别耗时 346 ms 和 348 ms。手动停止与退出面板后均已确认测试端口停止监听、转发已清理。

接入 GENERAL - UVC（`1902:3232`）后，USB Manager 识别到一台带视频接口的设备，CameraService 仍只列出两颗内置镜头。点击「UVC 直连」并授权后，设备公布 MJPEG 320×240、640×480 两档，实际协商 640×480，接口 1、备用设置 3、等时 IN 端点 `0x83`，每包最多 768 字节。首个带参数集的 H.264 关键帧耗时 507 ms。FFmpeg 识别到 H.264 High、640×480、YUV420P，连续帧亮度有变化。

通过无线 HDC 转发手机回环 RTSP/TCP，FFmpeg 连续解码 600.00 秒，共 5065 帧，平均 8.44 fps，墙钟耗时 602.28 秒。摄像头在描述符里声明的间隔为 333333 个 100 ns 单位，约 30 fps。清理调试日志、补充启动取消检查后的签名包复测 20.08 秒，解出 170 帧，平均 8.47 fps。首次和再次启动的首帧分别耗时 354 ms 和 391 ms。手动停止和退出诊断页后均确认监听与 HDC 转发已清理。物理拔插、YUY2 真机和其他型号仍待验证。

### 接入外设后复测

1. 用无线 HDC 连上手机，把 USB 摄像头接到 OTG 数据口。在诊断页点「刷新」，核对 USB 视频接口设备数和 CameraKit 镜头列表。
2. 点击对应设备的「UVC 直连」，在系统提示时允许访问 USB 设备。等画面格式、首帧耗时和帧数出现，保持页面可见。手机上的测试地址为 `rtsp://127.0.0.1:18556/uvc`。
3. 电脑安装 FFmpeg 后，在项目目录执行下列命令，将占位符替换成 `hdc list targets` 中的目标。最后一条默认连续解码 600 秒。脚本临时建立并回收回环转发，解码输出直接丢弃。

```powershell
python tests/usb_camera_probe.py --device "<设备ID>"
python tests/usb_camera_probe.py --device "<设备ID>" --decode uvc
```

4. 连续解码通过后拔出 USB，确认断开提示、端口关闭以及内置镜头未被开启。重插后刷新并再次点击开始。若 CameraKit 也提供镜头，可另选镜头和分辨率，点击「测试 USB 摄像头」，用 `--decode usb` 验证。复核彩条时点击「测试彩条」，改用 `--decode pattern`，默认 10 秒。脚本检查三条 RTSP 路径互斥。

## 1. 目标与技术选择

用户在**本机服务端 → 服务端设置 → 相机 → 镜头**选择外接 USB 摄像头。开启相机并出画后，本地预览和已开启的网络服务可同时使用该画面，用户可沿用现有地址观看、推流、抓拍和录像。首版支持列出多台设备、一次使用一台。拔线后停止该路视频、封存有效录像，屏幕显示断开原因。重新插入后由本机用户确认启用，避免将其他镜头的画面发给原观看者。

**优先使用 CameraKit。** 系统负责 USB 驱动、相机权限和输出协商，应用按连接类型和设备 ID 打开相机。先用目标设备完成一条「枚举 → 出帧 → 编码 → 远端解码」验证，再决定开发范围。USB 视频类设备（UVC）还可能只在 USB 总线上可见，此时按第 9 节评估直连。

| 真机观测 | 判断与下一步 |
| --- | --- |
| CameraKit 报告 USB，有可用预览档，能连续解码 | 纳入首版支持矩阵，记录实际可用的机型、系统版本、外设和档位 |
| CameraKit 报告 USB，缺少兼容档或启动失败 | 显示具体失败阶段，复核完整场景能力、实际像素格式、供电和占用情况 |
| 仅 USB Manager 可见视频接口 | 先排除系统正在占用、授权或连接问题，再单独验证 UVC 数据传输 |
| 两层都未发现设备 | 检查主机模式、OTG 数据线、供电和集线器，换已知可用的相机交叉验证 |

**首版范围。** H.264 优先，H.265 按编码器及下游能力开放。复用 OSD、旋转、镜像、手动或移动侦测录像，以及现有独立麦克风链路。USB 麦克风指定路由、UVC 云台与曝光控制、USB 与内置镜头合成、多 USB 同采列为后续功能。后台行为遵循系统的相机使用限制。

## 2. 平台依据和项目改动点

项目的目标和最低兼容版本均为 API 24。本机核对的 SDK 为 26.0.0.105，下表列出所依赖接口的起始版本。现有模块已声明 `ohos.permission.CAMERA`，在前台按现有流程请求。首次读取列表前若缺授权，提供「允许访问相机」入口。仅在需要声音时请求麦克风授权。相机枚举结果及格式支持需在目标系统上实测。[构建配置](../build-profile.json5) · [模块权限](../entry/src/main/module.json5)

| 接口 | 起始 API | 用途 |
| --- | --- | --- |
| `Camera_Device.connectionType`、`CAMERA_CONNECTION_USB_PLUGIN` | 11，NDK | 识别 USB，区分内置和远程相机 |
| `OH_CameraManager_GetSupportedCameras`、`RegisterCallback` / `UnregisterCallback` | 11 | 初始列表及设备状态变化 |
| `OH_CameraManager_GetSupportedSceneModes`、`GetSupportedCameraOutputCapabilityWithSceneMode` | 12 | 核对场景及相应输出组合 |
| `OH_CameraManager_GetSupportedFullCameraOutputCapabilityWithSceneMode` | 23 | 按支持场景读取含 YUV 的完整能力 |
| `OH_PreviewOutput_GetPreviewRotationWithoutDisplayRotation` | 23 | 在已绑定的预览输出上获取镜头旋转角 |

公开定义可在 OpenHarmony 参考文档和本机 SDK 的 `native/sysroot/usr/include/ohcamera/` 下复核。[Camera 类型和状态](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-camera-kit/capi-camera-h.md) · [CameraManager 接口](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-camera-kit/capi-camera-manager-h.md)

| 现有代码 | 需要解决的问题 | 计划改动 |
| --- | --- | --- |
| [camera_capabilities.cpp](../entry/src/main/cpp/camera_capabilities.cpp) | `CameraDevicesJson` 和 `CameraProfiles::Load` 只匹配前后位置。位置未指定会漏选，USB 报后置又可能被当成默认后摄 | 抽出共享设备匹配与档位查询，枚举、选择、启动和重建统一使用 |
| [CameraCapabilities.ets](../entry/src/main/ets/model/CameraCapabilities.ets)、[CameraProfilePicker.ets](../entry/src/main/ets/components/CameraProfilePicker.ets) | `{id,front}` 只表达两种朝向 | 增加连接类型、可用状态、原因、会话内显示名 |
| [Index.ets](../entry/src/main/ets/pages/Index.ets) | 默认镜头查找、前后翻转、偏好恢复、客户端连接自启、前台恢复均依赖朝向 | 区分期望源和实际运行源，所有自动入口统一检查 USB 确认状态 |
| [camera_streamer.cpp](../entry/src/main/cpp/camera_streamer.cpp)、[osd_pipeline.cpp](../entry/src/main/cpp/osd_pipeline.cpp) | 直连编码器并挂本地预览可能要求两路相机输出，单摄启动成功时还未证明有帧 | USB 先走单预览输出，共享像素处理，增加首帧和断流检测 |
| [napi_init.cpp](../entry/src/main/cpp/napi_init.cpp)、[RtspServer.ets](../entry/src/main/ets/model/RtspServer.ets)、[index.d.ts](../entry/src/main/cpp/types/libstreaming/index.d.ts) | 普通换源有忙态限制，现有状态仅有 `front` 和远端换档序号 | 新增带设备身份的操作、监视器、源状态快照与强制断开处理 |
| [dual_camera.cpp](../entry/src/main/cpp/dual_camera.cpp)、[DualCamera.ets](../entry/src/main/ets/util/DualCamera.ets) | 只按位置判断前后摄可能混入 USB | ArkTS 查询和原生启动都检查两个设备的内置连接类型 |

## 3. 本机操作与状态反馈

| 场景 | 交互规则 |
| --- | --- |
| 已在使用手机镜头时插入 USB | 刷新镜头列表，显示「已发现 USB 摄像头」，继续当前拍摄 |
| 首次选择 | 在镜头菜单按「内置」「USB」分组，显示「USB 摄像头 1」等会话内名称。停机时可选设备、档位和方向，再按现有流程启动服务、开启相机。开启前提示已启动的服务将提供该画面 |
| 多台同型号 | 连接期间保持编号，拔出后旧选择失效。通过独立显示名和插入顺序区分设备，列表刷新后保留当前连接的选择 |
| 运行中换源 | 首版从设置页执行「停止相机 → 选择 → 开启」。若有录像、推流、侦测或观看会话，提示具体占用项。工具栏的前后翻转仅作用于内置镜头，USB 下改为打开镜头选择页 |
| 只提供不兼容格式 | 列出设备和「当前设备没有可用的视频档位」，提供刷新。权限被拒、设备占用、启动超时分别提示 |
| USB 正在工作 | 显示实际源、采集尺寸及有效帧率范围。设置里仅展示可用对焦和帧率控制。关闭手电筒与双摄入口，OSD 设备名采用显示名 |
| 拔出或持续断流 | 清空本地最后一帧，显示「USB 摄像头已断开」或「视频已中断」，单独显示本次录像保存结果。提供「重新检测」「选择其他镜头」 |

**偏好迁移。** 保留 `ipcamSettings` 中的 `facing`、`cameraDevice_0/1`、`cameraSize_id_*` 等内置配置。新增 `camera.sourceKind`，旧配置缺少此项时按原朝向选择内置镜头。保存 USB 意图后，即使重启时设备缺席，也显示「等待选择 USB 摄像头」。旧版保存的 ID 若重新枚举为非内置，要求重选。

USB 设备 ID 仅作当前连接定位。首版跨启动只保存 USB 类别及可复核的分辨率、旋转、镜像偏好，具体 ID、FPS、对焦绑定本次连接。设备列表重排、重插复用 ID 或多台同型号都需要用连接实例校验。切回内置后恢复原设置。中英文提示沿用项目资源目录。

**自动操作。** 冷启动自动推流、RTSP 首客户端开摄、前台恢复、移动侦测开摄都检查同一份选择状态。USB 首次开启、进程重启、拔出或连接身份存疑后，必须由本机明确选择并启动。已运行且连接实例有效时，页面重建只重挂预览。手动停机和丢失设备立即撤销本次自动启动资格。重新开摄后，已中断的推流、侦测和录像由用户分别重新启动。

## 4. 设备模型和接口

在原生端创建与 `ServerHolder` 同寿命的设备监视器，持有独立 CameraManager。先注册状态回调，再枚举并合并期间的事件。列表只缓存值对象。启动时重查设备，按精确匹配创建 `Camera_Input` 后再释放 SDK 列表。监视器与运行中的采集会话各自管理资源。

建议新增以下接口，经 `libstreaming.so` 和 `RtspServer.ets` 提供给服务页。旧布尔朝向入口只解析内置镜头。新旧入口共用原生选源和校验逻辑。

| 接口草案 | 输入与结果 |
| --- | --- |
| `cameraCatalog(handle)` | 返回 `{revision, devices[]}`。每项含 `kind: builtin / usb`、`id`、`attachmentId`、`position: front / rear / unspecified`、`label`、`availability`、`reason` |
| `cameraProfiles(handle, ref)` | `ref = {kind, id, attachmentId}`。返回当前连接的可用采集宽高与状态。场景、格式和相机 Profile 由原生端按所选档位解析 |
| `startCameraSource(handle, request)` | 异步请求含 `ref`、宽高、编码 MIME、码率、编码器名、AVC Profile、GOP、旋转与镜像。返回 `{requestId, result, state}`，区分成功、过期、占用、失败、取消 |
| `cameraSourceState(handle)` | 返回 `{generation, runId, phase, activeRef, captureSize, encodedSize, ready, reason, lastRecordingResult}`，保留终止结果供页面重建读取 |
| `CameraCatalogChanged`、`CameraSourceChanged` | 沿用状态回调通知 ArkTS 重新读取快照。事件只作唤醒，界面按递增版本消除乱序 |

设备每次接入分配新的 `attachmentId`。每次启动、换档或回滚产生新的 `runId`，编码回调、超时任务和推流重试都要匹配它。`generation` 在源状态变更时递增。目录另用 `revision`，插入另一台设备只刷新列表。原有 `cameraRemoteSizeState` 由同一状态派生，补 `sourceKind`，USB 由新字段识别，页面优先读新快照。

**匹配规则。** 先看 `connectionType`，再看 `cameraPosition`。USB 即使报告前置、后置或未指定都进入 USB 分组。内置默认选择只接受 `CAMERA_CONNECTION_BUILT_IN` 和匹配朝向。远程连接排除在本机 USB 列表外。USB 的 ID 为空、重复且无法区分、连接已过期或类型变化时返回 `DEVICE_CHANGED`。权限对话框返回、异步启动结束和预览重挂时再次核对请求与连接。

## 5. 采集、预览和编码

```mermaid
flowchart LR
  A["CameraKit USB 输入"] --> B["一个 PreviewOutput"]
  B --> C["OsdPipeline<br/>NV12 或 NV21 转 NV12<br/>旋转、镜像、叠字"]
  C --> D["XComponent 本地预览"]
  C --> E["OH_AVCodec<br/>H.264 或 H.265"]
  E --> F["ServerHolder::PushVideo"]
  F --> G["RTSP、RTMP、HTTP-FLV"]
  F --> H["WebStream、抓拍、侦测"]
  F --> I["MP4 录像或已有转码器"]
```

1. **查能力。** 优先查询设备支持的 `NORMAL_VIDEO` 完整预览档位。另查通用预览能力作为默认会话候选，保存每档的有效场景。仅接受正偶数尺寸的 8 位 `CAMERA_FORMAT_YUV_420_SP`。同尺寸优先视频场景。对只支持默认会话的设备，允许预览和编码，帧率按可读能力展示。
2. **选档。** 检查编码器的尺寸、NV12 输入与码率范围，已知目标 FPS 时核对尺寸和帧率组合。固定角度按旋转后尺寸筛选，自动旋转先保留横竖任一方向可编码的候选。首次优先 1280×720，其次 640×480，再选最接近 720p 的有效档。显式选档失败提供可选低档。若视频模式配置失败，仅在同设备、同尺寸的通用预览档也存在时，用新会话再试一次。权限、拔出、设备忙直接返回。
3. **建会话。** USB 固定使用单路 CameraKit 输出，即使关闭叠字也启用 `OsdPipeline` 的取帧和预览功能。用 `PrepareCameraSurface` 预建接收面并绑定输出，在初始提交后查询旋转。自动角度不可得时取 0°，镜像独立按用户设置应用，初始关闭。用户可选 0/90/180/270°。先旋转和镜像，再叠字。90°/270° 时编码宽高互换，按最终尺寸复核编码能力再配置编码器，MP4 元数据旋转为 0°。
4. **传帧。** 校验实际格式、行跨度、缓冲区长度与乘法溢出。沿用 NV21 转 NV12、编码器实际 stride 和 UV 偏移处理。预览与编码各保留最新待处理帧，慢消费者丢弃旧帧。预览面销毁时只解绑 UI。若像素缓冲不可映射，报告 `BUFFER_LAYOUT_UNSUPPORTED` 并记录实际格式供适配。
5. **确认可用。** `StartRun` 完成并进入等待阶段。收到合法像素帧、当前运行实例的编码参数集和首个随机访问帧后进入运行态。H.264 需要 SPS/PPS，H.265 还需 VPS。启动阶段允许编码回调向本次实例收集参数，已就绪的参数和首个关键帧按顺序交给分发器。新录像、推流和视频订阅以 `ready` 为准。每个编码缓冲沿用一次单调时钟采样。
6. **调整控制。** 会话运行后再读 `GetSupportedFrameRates` 和 `GetActiveFrameRate`，允许设置驱动公布的完整范围并回读。区分采集范围、编码目标和实测 FPS。焦点控制按 `FocusInfoJson` 返回的模式开放。后开 HTTP 时对 USB 调用 `RequestKeyFrame()` 并等待下一个可解码帧，避免仅为网页预览重开外设。

**性能基线。** 720p NV12 每帧约 1.32 MiB，30 FPS 下每次全帧复制约 39.6 MiB/s，1080p30 约 89 MiB/s。按实际 CPU、温升和掉帧决定开放档位。后续仅在无需像素变换、驱动支持相应输出组合且实测收益明确时评估直送编码器 Surface。

## 6. 热插拔、并发和故障恢复

| 当前阶段 | 触发条件 | 下一阶段及动作 |
| --- | --- | --- |
| 空闲 / 等待设备 | 发现设备、用户刷新 | 更新目录，等用户确认 |
| 空闲 | 用户启动且授权、身份、档位检查通过 | 启动中，分配 `runId`，异步打开相机 |
| 启动中 | 会话及编码器启动 | 等待首帧，启动计时器 |
| 等待首帧 | 收到新参数集和关键帧 | 运行中，启用消费者，发布实际尺寸 |
| 启动中 / 等待首帧 | 授权撤销、拔出、配置失败或超时 | 结束中，释放已取得的资源，返回具体错误 |
| 运行中 | 当前设备消失、确定的输入故障、持续无帧或手动停机 | 结束中，按终止原因收尾 |
| 结束中 | 清理完成 | 手动停机回到空闲。拔出进入等待设备。其他错误保留原因和重试入口 |

**检测与判定。** CameraManager 回调复制 ID、连接类型和状态。当前设备的 `DISAPPEAR` 在入队前原子撤销对应连接的有效标记，阻止在途打开或同 ID 重插产生的误发。每次耗时调用返回和首帧发布前复核该标记。设备事件在控制队列处理，`APPEAR`、`AVAILABLE` 在 300 ms 内合并刷新。`UNAVAILABLE` 可能来自本应用正在占用，结合重枚举、输入错误与帧进度判定。其他设备事件只改目录。为 CameraInput、CaptureSession、PreviewOutput 注册错误回调，在控制队列核对会话身份。

**超时初值。** 从输出启动起 5 秒内应得到首个可解码关键帧。运行时分别记录最后一帧有效像素和最后一个编码视频帧的单调时间。连续 3 秒无进展时重查设备，仍有像素输入时请求关键帧；5 秒仍无进展则结束并区分输入停顿和编码停顿。极低 FPS 按至少三个预期帧间隔放宽。空画面也会产生视频帧，判断依据为帧到达时间。阈值在真机阶段校准。

**主动重配。** 用户换档沿用 `mediaControlMu → cameraMu` 和 `VideoChangeLease`，覆盖录像、正在连接或发布的 RTMP、移动侦测、抓拍、RTSP 与 FLV 订阅。沿用 HTTP 对多路 MJPEG 的限制。锁内确认状态并预约重配，耗时步骤放到工作线程。当前连接有效时，换档失败只按同一 `attachmentId` 恢复原档一次，恢复也失败则结束。已有 `ReplaceRun` 覆盖同步失败，需补首帧超时和拔出检查。

**异步操作的边界。** 现有 `VideoChangeLease` 在函数退出时释放。改由重配任务持有预约，直到目标档首帧就绪、回滚首帧就绪或收尾完成才释放。等待期间释放互斥锁，用独立计时器和帧回调通知控制队列继续处理。原生 `HasVideoSource()` 与页面 `videoSourceReady()` 对 USB 都要求连接有效且 `ready=true`，因为 `CameraStreamer::IsRunning()` 在打开阶段已可能为真。手动停止 USB 时也要结束原视频订阅，保证之后切换到别的镜头需要新建连接。

**设备强制断开。** 拔线不能被普通忙态拒绝。所有终止原因汇合到一次按 `runId` 去重的收尾流程。

1. 原生端将该实例标为结束中，关闭新视频消费者入口，使旧帧、抓拍结果、侦测触发和待执行启动请求失效。通知 ArkTS 取消权限等待、自动推流、重试计时器及 RTMPS 传输。
2. 禁止新录像写入、停止移动侦测触发。调用 `StopRtmpOutputs()` 取消包括连接中的发布。中断旧 RTSP 视频会话和 MJPEG 响应，丢弃视频队列。保留用户已开启的服务监听。
3. 复用 `StopCameraOutput()`，依次停止预览生产者、会话与输入，排空像素处理和编码回调。执行 `ResetVideoFormat(0, 0, ...)`，清除 RTSP 参数、FLV 读者、JPEG、快照和侦测基线。每次重建或回滚都在启动编码器前按实际输出尺寸重置。
4. 调用 `StopRecorderOutput()` 先排空转码器，再封口 MP4。区分无录像、已保存、无有效关键帧、封装失败。保留已完成分段，只有封口成功的文件进入归档。按录像票据记录实际结果，避免界面重复停止时用空操作的成功覆盖错误。沿用 `RecordingOwnership`，释放由该录像开启且仍归其所有的麦克风。
5. 发布终态快照。页面可见且 USB 被选中或正在工作时，每秒读取一次轻量状态，返回前台立即核对，独立于 HTTP 开关。新连接启动前核对上次收尾完成，旧回调只能影响其所属实例。

**线程与生命周期。** 相机和编码回调完成有效性检查后投递事件或数据，禁止在回调内同步关闭自身。等待首帧、设备调用、线程退出和 MP4 封口均避开 UI 线程以及回调需要的互斥锁。预览回调仅更新待挂载 Surface 并排队，避免持有 `g_holderMu` 时再取 `mediaControlMu`。服务销毁时先停止事件来源、注销监听，取消任务并排空回调，再释放管理器、线程安全回调和持有者。

## 7. 推流、录像及 Web 兼容

| 入口 | USB 运行时 | 断开或未就绪时 |
| --- | --- | --- |
| RTSP | 复用 H.264/H.265、TCP/UDP 和已有认证。按本次编码参数生成 SDP | 结束旧会话，清除待发包。USB 等待期间向新的视频请求返回 503 |
| RTMP / RTMPS | 首验 H.264，增强 HEVC 另测服务端兼容 | 取消连接、停止发布并撤销该运行实例的重试 |
| `/live.flv` | H.264 和可选 AAC，已就绪的 HEVC 沿用 501 | 已有读者退出。在 `FlvStream::Open` 判断上次编码类型前先检查 USB 就绪状态，断开返回 503 |
| `/video`、`/snapshot.jpg`、`/getsnapshot` | 复用 WebStream 解码、MJPEG 和新鲜抓拍 | 终止旧 MJPEG 响应。USB 丢失时新请求返回 503，阻止旧帧被保存或重新发送 |
| `/serverinfo` | 追加 `source=usb`、`source_state=running`、`capture_resolution`，原 `resolution` 仍是编码尺寸。USB 下 `encoder=usb` | 显示 `source=none`、`source_state=disconnected`、`encoder=none` 及 0×0。保留内置镜头原有枚举 |
| `/size`、`/sizeN` | 绑定当前设备的有序采集档位，按本次目录快照取索引并按尺寸重新验证。远端选择仅影响本次运行 | 忙 409、未知档 404、相机关闭 503、重建失败 500。仅在目标档就绪后返回 200 空正文 |
| `/light`、`/camswitch` | 网页隐藏这两个操作，原生端拒绝，按当前命令失败约定返回 503。手机内置镜头继续按原语义工作 | 禁止远程触发 USB 切入或自动回退到内置镜头 |
| 录像、抓拍、侦测 | 复用共享码流或现有录像转码器，侦测从本次新画面建立基线 | 已封口录像继续可回放，未完成抓拍明确失败，旧侦测事件作废 |

在 [rtsp_server.cpp](../entry/src/main/cpp/rtsp_server.cpp) 增加只结束视频会话的操作，现有 `ResetVideoParams` 只清参数。在 [http_server.cpp](../entry/src/main/cpp/http_server.cpp) 为 MJPEG 和在途快照绑定来源，旧连接在换源时退出。Web 仅展示类型、状态、尺寸和能力，设备 ID、序列号均留在本机。完整 HTTP 契约需覆盖网页控制台自身及旧客户端。

**远端换档示例。** `GET /size?format=json` 在原有 `currentIndex`、`sizes` 以外返回匿名版本号 `profileVersion`。镜头、连接实例或有序档位表变化时更新版本。网页提交 `GET /size1?version=27`，服务端在预约重配时原子校验版本，过期返回 409 并提示重新读取。旧客户端的 `GET /size1` 仍按请求到达时当前镜头的列表解释。换档请求只调整当前设备，无法选择其他镜头。

## 8. 真机验证和交付计划

**第一步先测目标设备。** 以项目有验证记录的 JUY-AL50 为首台候选，另选一台 API 24 设备及平板或二合一设备。准备一台常规 UVC 摄像头和一台采集卡，分别通过 OTG 直连与带独立供电的集线器测试。占用唯一 USB 口时采用无线调试或本机采集日志。这里的机型均为测试候选，实际 USB 支持待测。

| 阶段 | 工作内容 | 完成条件 | 粗估人日 |
| --- | --- | --- | --- |
| P0 可行性 | 记录插拔前后 CameraKit 设备、连接类型、场景、档位、错误码；单路取帧、H.264 编码和 RTSP 播放 | 至少一套目标硬件连续解码 10 分钟，拔出能检测。若全失败，先定位到第 1 节的具体分支 | 1–2 |
| P1 选源和出画 | 设备模型、列表、偏好迁移、单输出预览、独立方向及就绪判断 | 多台可选，重排不串源，预览和 RTSP 画面方向一致 | 3–5 |
| P2 断开与下游 | 监听、超时、强制停流、旧连接隔离、录像结果、Web 状态和重试取消 | 录像或推流中拔出能安全收尾，重插后由用户重新启动 | 4–6 |
| P3 回归和兼容 | 主机测试、真机压力、功耗、设备清单、中文和英文界面 | 验收表逐项留证，发布说明按实测设备和档位给出支持范围 | 2–4 |

按一名熟悉本工程的开发者、样机和配件到位估算，CameraKit 路线约 **10–17 人日**。原始 UVC 直连需在验证传输可行后另行估算。

### 验收清单

| 项目 | 操作与通过条件 |
| --- | --- |
| 枚举与权限 | USB 上报前、后、未指定三种位置均正确分组。远程设备、无效格式、重复 ID、权限拒绝和重新授权均有明确结果 |
| 连接身份 | A、B 两台同型号并存，拔掉未选中的 B 不影响 A。拔 A 后马上接 B 并模拟复用 ID，进入等待确认。旧的权限结果、错误回调和重试均不得开启 B 或手机镜头 |
| 图像与码流 | 用带文字和色块的画面核对四种旋转、镜像、OSD、色偏和宽高。RTSP 实播，HTTP 后开仍出画，检查 AVC 的 FLV 与 HEVC 的 501 |
| 换档竞态 | 网页拿到列表后换相机，旧版本换档返回 409。模拟目标档无首帧、回滚期间新订阅、拔出与重插。核对旧连接已失效，预约最终可释放。HEVC 拔出后 FLV 返回 503 |
| 故障注入 | 在打开中、首帧前、换档中、录制中、移动侦测触发时、RTMP 连接中和发布中分别拔出。模拟只收到 UNAVAILABLE、无事件停帧、回调丢失、HTTP 关闭及页面隐藏 |
| 隔离与恢复 | 保持旧 RTSP、FLV、MJPEG 客户端后拔出，另选手机镜头。旧连接收不到新画面，抓拍无残帧，侦测无跨源误触发，旧 RTP/SDP 参数不复用 |
| 录像完整性 | 普通、带麦、分段和转码各测一次。拔出前已有关键帧的有效段可解码、拖动和回放。无关键帧、磁盘满或封装失败时界面如实反馈。独立开启的麦克风按其原有所有权处理 |
| 压力和性能 | 建议目标为已支持的 720p 固定档连续推流 2 小时、插拔 50 轮，零崩溃和串源。统计启动至首个关键帧 P95、断流发现时间、实测 FPS、丢帧、内存、线程数、文件描述符和温升。首帧 P95 目标 ≤5 秒，资源无持续增长 |
| 既有功能 | 老配置升级后前后摄、测试图案、双摄条件显示、远程换档、前台恢复和自动开摄按原配置工作 |

主机回归在 `tests/camera_resize_test.cpp` 的相机替身补连接类型、场景、热插拔及注入失败，扩展 `camera_settings_test.cjs`、`service_page_test.cjs` 检查选择和异步竞态。用 `video_source_stop_test.py`、`media_cache_reset_test.py`、`remote_size_control_test.py`、`http_size_loopback_test.py`、`recorder_archive_test.py`、`rtmp_retry_test.cjs` 检查收尾与协议。真机用 [device_stream_smoke.py](../tests/device_stream_smoke.py) 检查 RTP 和归档，再用播放器解码并核对实际画面。[真机验证方法](../README.md)

每次实测记录「设备型号 / 系统与 API / 外设型号 / 供电连接 / CameraKit 类型 / 可用场景与档位 / 实际像素布局 / 首帧耗时 / 实测 FPS / 拔出与恢复 / 录像回放 / 错误阶段及代码」。可用档、失败档分别记录，附匿名化日志。

## 9. 仅 USB 总线可见时的 UVC 直连验证

诊断页使用 USB Manager 获取用户授权，C++ 工作线程读取等时视频流。兼容性取决于系统返回的文件描述符是否支持 usbfs 操作。相关实现见 [UsbCameraDiagnostics.ets](../entry/src/main/ets/components/UsbCameraDiagnostics.ets)、[uvc_capture.cpp](../entry/src/main/cpp/uvc_capture.cpp) 和 [uvc_transfer.cpp](../entry/src/main/cpp/uvc_transfer.cpp)。

1. 检查 `SystemCapability.USB.USBManager`。通过 `usbManager.getDevices()` 遍历每个配置及接口，在复合设备上按接口类 `0x0E` 识别 VideoControl 和 VideoStreaming。显示候选设备，用户点选后再调用 `requestRight`、`connectDevice`，拔出后重新申请临时授权。
2. 用 `getRawDescriptor` 读取格式、帧尺寸、帧间隔和端点。原生端复制 `getFileDescriptor` 返回的授权句柄，ArkTS 随即关闭原管道。工作线程仅申请视频流接口，优先选择 MJPEG、接近 640×480 的档位。占用时返回失败。
3. 通过 `USBDEVFS_CONTROL` 完成 Probe/Commit。先读取当前 Probe 并保留设备字段，再写入格式、帧编号与帧间隔，回读后按实际载荷选择备用设置。这台设备以 26 字节的 Probe 完成协商。等时传输队列包含 8 个请求，每个请求 16 个分包。批量端点待适配。
4. 解析每个有效载荷头、FID、EOF 和错误标志，校验长度，丢弃残帧并限制单帧大小与缓冲池。先验证 MJPEG 解码到 NV12，再验证 YUY2 转 NV12。以 1280×720、30 FPS 计算，原始 YUY2 约 442 Mbit/s，USB 2.0 还需承担协议开销，优先实测压缩档。
5. [uvc_encoder.cpp](../entry/src/main/cpp/uvc_encoder.cpp) 把完整帧转为 NV12，复用 `CameraStreamer` 的缓冲区编码和诊断 RTSP 服务。停止时撤销并回收传输请求，恢复备用设置 0，释放接口和授权句柄。旋转、镜像、叠字和本地预览留待正式选源阶段。
6. **进入产品开发的条件**为目标普通应用包能稳定取得接口、收到完整帧、连续解码和推流 30 分钟，并完成 20 次拔插且无残留传输或串源。失败时保留 CameraKit 支持矩阵，按接口占用、带宽、解码或平台能力记录原因。

本机 SDK 的 `toolchains/lib/PermissionDefinitions.json` 将 `ohos.permission.ACCESS_DDK_USB` 列为 `system_basic`、`system_grant`。普通应用原型采用公开 USB Manager 接口。接口定义与传输条件见 `ets/api/@ohos.usbManager.d.ts` 及 [USB Manager 参考文档](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-basic-services-kit/js-apis-usbManager.md)。
