# Metal 4 与 Iris 开发验证

启动器基线为官方 Amethyst-iOS `f98c413`。当前可构建独立 M0a 探针、Minecraft 26.3 Fabric 诊断模组和原生太阳阴影样包。启动器的实例设置可导入 Metal 4 和 Iris 光影包。

## 构建

GitHub Actions 的 **Metal 4 M0a** 工作流在 Xcode 27.2、iOS 27.2 SDK 和 Gradle 9.8.2 下构建。启动器和探针最低支持 iOS 27.0。也可在 macOS 上执行以下命令。

```sh
bash scripts/select_xcode_27_2.sh
python3 scripts/m0a_baseline.py --download depends/m0a
bash metal4/m0a/build_ios.sh artifacts/m0a depends/m0a/MoltenVK-ios.tar
bash metal4/build_ios.sh artifacts/metal4
gradle -p metal4/fabric check build
```

构建启动器 IPA 时，将 `METAL4_DIST_DIR` 指向上一步的 `artifacts/metal4` 绝对路径。内置太阳阴影样包使用 MSL 4.1 编译，沿用原包格式和着色入口。Minecraft 26.3 的现有游戏渲染继续由 Vulkan Shim 和官方预编译 MoltenVK 1.4.2 提供，太阳阴影的游戏画面接入属于 M0b。

## 真机验收

用目标签名在 iPhone 16 上安装独立探针 IPA，分别运行 MetalFX、Vulkan 流水提交和 Vulkan 等待完成。每次运行会把 UTF-8 `.log` 写入应用的 Documents。可在「文件 → 浏览 → 我的 iPhone → Amethyst M0a」找到日志，或在探针界面点「分享日志」导出文件。探针验证 2×／3× 超分、颜色与深度读回、槽位释放和缺失提交。报告记录 iOS 小版本和设备型号，验收记录另附签名方式。

2026-11-29，iPhone 16（A18，iOS 27.3 build `24C5049f`），SideStore 自签，探针 0.2（`c47f4bc6`，iOS 26.2 SDK）。三份 Documents 日志均以 `status=0 interrupted=no` 结束。Vulkan 两种提交模式均通过六帧、两槽及 D32／D32S8 读回。流水模式验证了槽位复用等待 Metal 释放，两种模式的模拟提交失败均未推进计数器。MetalFX 的五条 2× 路径及 3× 色阶检查通过。联合降噪 2× 的独立 GPU 样本为 15.040–22.704 ms。游戏内热机 P95 等待 M0b 测量。 [探针构建](https://github.com/bp00qd-sudo/RAYLauncher/actions/runs/46232287524)

## Minecraft 26.3 启动器真机验收

开发 IPA 支持启动器本地账户下载。手动构建同类 IPA 时，给 `make package` 加上 `ALLOW_LOCAL_DOWNLOADS=1`。

从 **Minecraft 26.3 iOS development IPA** 工作流同一次运行下载两个产物。解压 `raylauncher-minecraft26-dev-*` 后，把其中的 `RAYLauncher-Minecraft26-dev.ipa` 交给 SideStore。用原签名身份覆盖安装，以沿用 `org.angelauramc.amethyst` 的应用容器和实例目录。`verification.json` 记录打包校验及 IPA 的 SHA-256。解压 `raylauncher-minecraft26-fabric-*` 后，把其中的 `amethyst-metal4-fabric-*.jar` 放入测试实例的 `mods/`。

记录 iPhone 型号、iOS 版本及 build、SideStore 签名方式、实际签名中的 `get-task-allow`、内存与扩展虚拟地址权限、JIT 工具版本和 IPA 的 SHA-256。开发包使用 Java `25.0.5.0.3`，包含 iOS 镜像代码缓存的 `UpcallStub` 修复。JVM 崩溃时，把 Documents/Logs 里的启动器 `.log` 和同名开头的 `-hs_err_pid*.log` 一起保留。每次退出并重新打开应用后再切换测试配置。 [OpenJDK 修复](https://github.com/AngelAuraMC/angelauramc-openjdk-build/pull/17) · [运行时构建](https://github.com/Raymon82777/angelauramc-openjdk-build/actions/runs/40983874476)

2026-12-05，iPhone 16（iOS 27.3 build `24C5049f`），SideStore 自签，启动器 `e1140e91`。原版 26.3 已运行 SDL 日志回调，选中 Vulkan 与 MoltenVK 1.4.2，并创建 SDL UIKit 窗口。游戏调用桌面 macOS 菜单接口时因 JNA 加载失败而退出，主菜单、游戏世界和实际帧呈现仍待复测。

同日，`6dd00b1a` 在同一设备上进入原版主菜单，触控未能操作菜单。后续构建统一使用 SDL 的逻辑坐标处理窗口尺寸与菜单点击，并保留 Metal 图层的原始像素尺寸。复测全分辨率横屏时，检查 SDL 窗口为 `852×393` 点，Vulkan 交换链为 `2556×1179` 像素。停留在主菜单时，日志应停止重复创建同尺寸交换链。

`222615b` 在同一设备上恢复了触控并进入原版单人世界。Fabric Loader `0.19.5` 与固定版本的 Fabric API、Sodium 也通过世界渲染检查。加入 Vitrail 后，Vulkan、JNI 和 Sodium 仍正常运行。首帧诊断记录为 `noPackWanted=false`、`drawingPack=false` 和 `effectiveOit=false`，崩溃报告记录当时的游戏透明设置为 `shader`。光影关闭时的组合验收需在进入世界前应用两项设置，再采集新一轮首帧日志。

同日 `041031Z` 的 `222615b` 真机复测记录了 `noPackWanted=true`、`drawingPack=false` 和 `effectiveOit=true`。JNI ABI 检查通过，Minecraft 26.3 以 Vulkan 和 MoltenVK 1.4.2 渲染单人世界，Sodium 初始化后报告 57 个可见区块。该结果覆盖 iOS 27.3 上光影关闭时的世界渲染。

同一构建的后台复现日志显示，单人世界已经存档并暂停，随后 `vkAcquireNextImageKHR` 提交的 Metal 命令因后台 GPU 权限被拒绝，MoltenVK 报 `VK_ERROR_DEVICE_LOST`，渲染线程退出。修复需在场景失去活跃状态时停止开启新帧，确认已提交的 GPU 工作进入调度后再进入后台，并在场景重新活跃后恢复渲染。涉及 UIKit 调用的渲染线程收尾需要避免与主线程互相等待。真机复测需覆盖世界内快速切换和加载期间切换。 [Apple Metal 后台处理](https://developer.apple.com/documentation/metal/preparing-your-metal-app-to-run-in-the-background)

整改版使用官方 MoltenVK 1.4.2 和独立的 Vulkan Shim。场景失活时关闭 Vulkan 入口，Java 客户端在 `runTick` 和 `renderFrame` 停驻，私有单人服务器继续执行已有的暂停存档路径。进入后台时，启动器最多等待 80 ms，检查已进入驱动的同步 Vulkan 调用是否返回。该日志记录 Vulkan 调用排空，Metal 调度仍需真机验证。回到前台后先更新 SDL 尺寸与焦点，再恢复渲染。日志若显示 `restart required`，需要从应用切换器关闭 Amethyst 后重新打开。

同日 `041450Z` 的 `222615b` 日志记录了在世界内启用 Complementary Unbound r5.9。Vulkan／MoltenVK 1.4.2 绘制了光影包的地形、实体、阴影和全屏合成。Vitrail 记录 `2556×1179` 的 10 个颜色目标占 202 MiB，`final` 前有 7 个全屏 pass。截图确认 `Low`、零个手动覆盖选项。Metal HUD 样本显示 28.17 FPS、GPU 35.26 ms、片元 GPU 30.02 ms，热状态为 `Serious`，并提示合并使用相似附件的渲染 pass。

同日 `042232Z` 重启复测载入了此前启用的 Complementary Unbound r5.9。首帧诊断记录为 Vulkan／MoltenVK 1.4.2、`noPackWanted=false`、`drawingPack=true` 和 `effectiveOit=false`，Sodium 报告 118 个可见区块。iOS 27.3 的光影绘制预检通过。热机 P95 与半分辨率空间超分待测。

同日 `e51ade7` 在相同设备上完成原版、Complementary r5.9 和 OIT 开启时的单人世界切换回归。`065644Z` 记录 `effectiveOit=true`，以及后台存档、Vulkan 调用排空和前台交换链重建。`4d30186` 的 iOS 27.2 SDK 探针通过 MSL 4.1 预编译太阳阴影库与管线创建、MetalFX 五条必需 2× 路径，以及 Vulkan／Metal 两种提交模式。紧凑材质联合降噪 2× 的三帧 GPU 样本为 22.534、18.695、19.246 ms。

1. **原版 26.3。** 创建干净实例。启动器会在启动时把 `preferredGraphicsBackend:"vulkan"` 写入实例的 `options.txt`。进入世界并移动视角，检查触控、键盘、旋转、退回标题页和重新进世界。保存实际 Vulkan 和 MoltenVK v1.4.2 的游戏日志。游戏可能从 Vulkan 回退到 OpenGL，验收以本次日志为准。
2. **Fabric 诊断。** 使用 Fabric Loader `0.19.5` 和诊断模组进入世界。日志应有 `Native ABI no-op (passed=true)`，且 `[AmethystM0a] Live world render` 显示 Minecraft `26.3`、Vulkan、MoltenVK、Java 25 和 LWJGL `3.4.3`。保留 Sodium 的 LWJGL 版本检查。
3. **Sodium。** 加入 Fabric API `0.166.2+26.3` 和 Sodium `0.9.2+mc26.3`。在地形可见的世界移动并等待加载，日志应有 `Sodium world state (initialized=true, visibleChunks=…)`，其中可见区块数大于零。
4. **Vitrail 旁路。** 在同一模组组上加入 Vitrail `0.13.0-beta` 的 26.3 构建。在标题画面打开 Vitrail，切到「光影：已禁用」并应用，确认 `vitrail/pack.txt` 的 `enabled=false`。如果此前选过光影包，记录文件中的选包行，关闭并重开后选包应保留。在视频设置的 Quality 页开启「改进透明显示」并应用，再进入世界。首帧日志应有 `noPackWanted=true`、`drawingPack=false` 和 `effectiveOit=true`。
5. **Complementary 预检。** 在复制的实例中，从 Modrinth 下载并导入原版 Complementary Unbound r5.9 ZIP。用 `baseline.json` 的哈希核对 ZIP。选 `LOW`，在 Vitrail 界面开启光影后重新进世界，收集实际 Vulkan 日志、`drawingPack=true` 和画面。记录编译失败或回退原因。 [Complementary Unbound r5.9](https://modrinth.com/shader/complementary-unbound/version/w6dISYOd)

验收时打开启动器设置中的「检查游戏完整性」。`baseline.json` 包含 Fabric、Sodium、Vitrail 和 Complementary 的下载地址与摘要。报告同时保存启动器和游戏日志，并注明测试的 iOS 27 小版本和构建号。

## M0b 真实帧交接

用 SideStore 覆盖安装同一构建的开发 IPA，并在 Fabric 实例的 `mods/` 中替换旧的 `amethyst-metal4-fabric` JAR。保持「渲染器」为自动，启用「改进透明显示」，禁用 Vitrail 光影。使用启动器的 JVM 参数选择 `-Dray.m0b=baseline`、`-Dray.m0b=pipeline` 或 `-Dray.m0b=wait`，每次切换后完全退出再启动。省略参数时沿用现有 Vulkan 路径。

`baseline` 观察附件和后台排空。`pipeline` 和 `wait` 额外复制 OIT 前的世界深度和 3D HUD 前的世界颜色，分别用 GPU 事件等待和 CPU 等生产方完成两种方式交给 Metal 4。游戏由原 Vulkan 交换链呈现。采集日志记录实际格式、投影、颜色校验值、深度样本和槽位回收。测试时保留 `Documents/Logs` 中各模式的 `.log`，并附固定景物的截图。以同场景、同分辨率和相同 Metal HUD 状态在前台运行 `baseline` 与 `pipeline`，用 Metal trace 对照 GPU P95，日志中的 Metal-only P95 用于定位消费阶段。

仅用 iPhone 测试时，两轮都加 `-Dray.m0b.benchmark=true`。沿用同一存档与视角，保持前台，不切菜单、不转屏，等待预热 15 秒和接下来的 960 帧，然后导出 `.log`。`[M0b Benchmark]` 记录两次呈现调用返回之间的间隔，以及 Vulkan 渲染到交换链 blit 的 GPU 时间。每四帧写一对 GPU 时间戳，查询失败时仍记录呈现调用间隔。独立 Metal 采样继续使用 `Metal-only GPU sample` 指标。完整的 Vulkan→Metal 跨队列交接需单独测量。

直接测交接时安装支持采样的 IPA 和 JAR，使用 `-Dray.m0b=pipeline -Dray.m0b.measureHandoff=true`。进入世界后保持前台约 30 秒。预热 240 帧后，每四帧在 Vulkan 颜色拷贝后记录两个时间戳，要求它们有区分度以排除驱动的 CPU 计时回退。同步采样将最早的 GPU 标记换算为主机时间。Metal 4 完成回调提供就绪等待之后、读回命令缓冲的 GPU 起止时间。120 个样本均通过时，`[M0b Handoff]` 报告拷贝后标记到 Metal GPU 开始及完成的两项 P95。添加交接路径造成的整帧开销另用 `baseline` 和 `pipeline` 对照。

单独验证槽位竞争时，在 `pipeline` 外同时加 `-Dray.m0b.verifyReuse=true`。进入世界后保持前台与屏幕方向稳定，等至少 240 次读回完成。诊断会短暂延迟一帧 Metal 读取。日志先记录后继帧的深度写入等待槽位释放，随后在该帧完成 Metal 读回时记录 `Reuse verification PASS`。测速时去掉这个参数。

在 `pipeline` 下测试快速切换、锁屏、加载中切换和旋转。复核 Vulkan 队列已调度、原 present 和离屏采集均已完成，返回后能继续渲染、存档和触控。M1 的独占 Metal 呈现、后续 Native MRT、轻量阴影与 Iris `final` 使用各自的验收场景。

2026-12-05，iPhone 16（A18，iOS 27.3 build `24C5049f`）在 `89b064ed` 上通过真实帧交接、双槽 GPU 等待和后台排空复测。`100509Z`（`pipeline`）与 `100908Z`（`baseline`）在用户记录的 Normal 热状态下各采集 960 帧，均在待机限帧前结束。Vulkan 渲染至交换链 blit 的 P95 为 14.124 与 13.574 ms，Metal HUD 显示间隔 P95 均为 16.65 ms。

同一设备在 `c60b4e70` 的 `112012Z` 日志中采到 120 个有效样本。场景分辨率为 2556×1179，开启 OIT，关闭 Vitrail 光影，深度格式为 D32。从 Vulkan 拷贝后标记到 Metal 读回命令缓冲开始和完成的 P95 分别为 3.888 和 3.957 ms。该区间包含发布就绪信号和跨队列调度。切后台时 16 个 present fence 全部完成，原呈现与采集均已排空。

### M0b 轻量阴影和普通时域 2×

安装同一构建的 IPA 和诊断 JAR。设置 `-Dray.m0b=pipeline`，每次启动再选一个增强参数。

| JVM 参数 | Metal 离屏输出 |
| --- | --- |
| `-Dray.m0b.enhance=shadow` | 半分辨率线性颜色与屏幕空间太阳接触阴影 |
| `-Dray.m0b.enhance=temporal-d32` | 普通时域 2×，由共享 D32 降采样到半分辨率 D32 |
| `-Dray.m0b.enhance=temporal-d32s8` | 普通时域 2×，由共享 D32 降采样并写入半分辨率 D32S8 |

测试使用世界的 Vulkan 合成颜色和 `solidDepth`，jitter 为零。静态几何按当前和上一帧相机重投影，遮挡变化或颜色差异通过 reactive mask 降低历史权重。屏幕继续由 Vulkan 呈现。2556×1179 的源缩小到 1278×589，再精确放大到 2556×1178。

在同一存档和白天的视角路线开启 OIT，关闭 Vitrail 光影。分别跑两个时域档，每档保持前台约 30 秒并缓慢转动视角。日志里查看 `[M0b Enhance]` 的模式、分辨率、history reset、输出哈希和运动样本。Metal 消费端 GPU P95 在预热 240 帧后每 120 个有效帧报告，包含深度准备、阴影、MetalFX 和采样。完成后导出两份 `.log`。

iPhone 16 的 `8bdcc9f8` 在四轮真机测试中均出现共享槽等待。全程 Fair 的两轮中，D32（`115819Z`）和 D32S8（`115704Z`）按 Metal HUD 的呈现间隔分别约为 39.7 和 38.7 FPS，两轮消费端 GPU P95 的范围分别为 23.082–28.995 ms 和 24.550–42.257 ms。另两轮从 Normal 开始，进入 Fair 后也出现掉帧。D32S8 的 `120100Z` 切后台时 Vulkan present fence 全部完成，采集排空超时。当前全分辨率 Vulkan 世界与离屏增强共享 GPU，输出性能取决于后续把世界渲染源真正降到输入分辨率，并将超分结果用于最终呈现。

离屏增强最多允许一帧 GPU 工作在途。前一帧仍在执行时跳过增强，两个共享槽不可用时跳过采集。日志用 `Skipped offscreen effect` 和 `Skipped capture` 记录次数，连续性中断会重置历史。后台排空以 GPU 的就绪和释放值为准。复测掉帧和切后台时可优先跑一次 D32S8，发回日志用于检查跳帧与排空结果。

`378e1b5e` 的 D32S8 日志 `122852Z` 和 `123153Z` 各记录两次后台排空，四次均完成 16/16 个 present fence。回到前台后，场景重新创建采集槽，重置时域历史并读回增强帧。两次测试的旋转过程也记录了横屏与竖屏采集尺寸重建。

### 半分辨率 Vulkan 对照

沿用 `378e1b5e` 或更新的开发 IPA，在 Fabric 实例的 `mods/` 中换用 `amethyst-metal4-fabric-0.2.1-m0b.jar`。使用 Vitrail `0.13.0-beta+mc26.3`，在标题画面禁用光影，开启「改进透明显示」。两轮均使用 `-Dray.m0b=baseline -Dray.m0b.benchmark=true`，移除之前测试离屏增强的 `-Dray.m0b.enhance` 参数。A 轮使用默认分辨率。B 轮加 `-Dray.m0b.worldScale=50`，将世界宽高各缩到 50%，再以 Vulkan 双线性滤波放大。2556×1179 的横屏窗口应在 `[M0b World Scale]` 记录中显示 `source=1278x589 output=2556x1179`，2D GUI 使用完整窗口像素。

每轮从同一热状态开始，使用同一存档、路线、帧率限制和垂直同步设置。进世界后保持横屏和前台，按同一路线移动或转动视角，避免闲置限帧。测量先预热 15 秒，再采集 960 帧。两条 `[M0b Benchmark]` 汇总分别记录呈现调用间隔（`n=960`）和含 GUI、放大及交换链 blit 的 Vulkan GPU 时间（`n=240`）。从「文件 → 我的 iPhone → Amethyst → Logs」导出两份 `.log`，并记录测量期间的热状态。

`125011Z` 和 `125221Z` 的真机记录均使用 `-Dray.m0b=pipeline`。全分辨率到 50% 世界分辨率的 Vulkan GPU P95 从 15.085 ms 降到 7.999 ms。M1 的 `off` 对照另行关闭 M0b 采集并隐藏游戏 HUD。

## M1 Metal 独占呈现

使用同一构建的开发 IPA 与 Fabric 诊断 JAR。每次切换参数后完全退出应用再启动。

| JVM 参数 | 呈现方式 |
| --- | --- |
| `-Dray.m1.present=off` | 原 Vulkan 交换链，省略参数时使用此模式 |
| `-Dray.m1.present=copy` | Vulkan 绘制完整帧，Metal 通过显示回调呈现 |
| `-Dray.m1.present=bilinear` | 隐藏 HUD 的可用世界帧以半分辨率 Vulkan 渲染，由 Metal 双线性放大 |
| `-Dray.m1.present=spatial` | 隐藏 HUD 的可用世界帧以半分辨率 Vulkan 渲染，由 MetalFX 空间超分 |

先用 `copy` 核对标题、菜单、手持物、原版 HUD、触控、旋转、存档与前后台。运行 `bilinear` 和 `spatial` 时，两轮都加 `-Dray.m0b.worldScale=50`，使用 Vitrail `0.13.0-beta+mc26.3`，关闭光影并开启改进透明显示。进入同一存档后按 F1 隐藏游戏 HUD。打开游戏 HUD、暂停菜单或出现额外 GUI 绘制时，继续显示完整的 Vulkan 合成帧。VSync 开关影响游戏侧的提交节奏，物理显示始终由 `CAMetalDisplayLink` 驱动。

每轮需保留 `.log`。独占模式的后台记录应出现 `owner=metal markers completed=yes`，并确认 Metal 呈现队列与共享槽排空。场景关闭前，若 Vulkan 队列尾标记尚未准备好，主线程在总排空期限内最多等待 30 ms，由工作线程完成缓冲准备。同一场景代际只提交一组标记。Vulkan 回退路径继续用 Vulkan present fence 验证已发出的呈现。真机验收还需比较原 Vulkan 与 Metal 显示的颜色、Y 方向、触控和恢复画面。

性能对照分三轮，分别设置 `-Dray.m1.present=off`、`-Dray.m1.present=bilinear` 和 `-Dray.m1.present=spatial`。三轮均加 `-Dray.m1.benchmark=true -Dray.m0b=off -Dray.m0b.worldScale=50`，隐藏 HUD，并保持相同方向、VSync、帧率上限、路线和起始热状态。`off` 使用 50% 世界分辨率、Vulkan 双线性放大和原交换链。前台保持 15 秒完成预热，再采集 960 帧。`[M1 Benchmark]` 记录半分辨率交接、全分辨率呈现输入、GUI 阶段回退、Vulkan 双线性放大次数和跳过交接的帧数。`off` 的 `vulkanBilinearCount` 应为 960。比较 Metal 显示模式时另核对实际显示间隔与 drawable 呈现统计。

触屏测试可在三轮都加 `-Dray.m1.benchmark.hideHud=true`，进世界后自动隐藏一次 Minecraft HUD。此后 F1 仍可切换 HUD。`[M1 Scale]` 记录世界缩放资格和半分辨率交接的状态变化。`spatial` 验收需同时看到 `MetalFX spatial ready`、`lowResBypassFrames` 大于零，以及 `Metal GPU` 汇总里的 `mode=spatial`。

### iPhone 16 半分辨率对照

三轮均使用 `1278×589 → 2556×1179`、VSync、60 FPS 上限、自动 JVM 堆上限 1536 MiB，关闭光影和 M0b 采集，自动隐藏 Minecraft HUD。正式采集各为 960 个游戏帧，Vulkan GPU 每四帧采样一次。实际显示 FPS 和长间隔根据 Metal HUD 在基准窗口内的显示间隔计算。Metal 呈现 GPU P95 为每 120 帧汇总的范围。

| 模式与日志 | 实际显示 FPS | 显示间隔 ≥ 25 ms | Vulkan GPU P95 | Metal 呈现 GPU P95 | 热状态 |
| --- | ---: | ---: | ---: | ---: | --- |
| Vulkan 双线性 `off` · `062129Z` | 58.99 | 16 | 7.746 ms | — | Nominal → Fair，约第 11.3 秒 |
| Metal 双线性 `bilinear` · `061925Z` | 60.09 | 0 | 6.206 ms | 2.34–2.43 ms | Nominal |
| MetalFX 空间超分 `spatial` · `060944Z` | 59.97 | 2 | 10.110 ms | 11.50–12.30 ms | Nominal → Fair，约第 15.3 秒 |

`off` 记录 960 次 Vulkan 双线性放大。`bilinear` 和 `spatial` 的 960 帧全部以半分辨率交给 Metal，均未回退至全分辨率、补做 Vulkan 放大或跳过交接。`spatial` 的两次约 33 ms 显示间隔都发生在显示回调取不到新 Vulkan 帧时。三轮各约 16 秒，覆盖短时表现。后续热机测试继续按热状态对照两队列数据。

### M1 双队列热机复测

Vulkan 发布空间超分帧后，MetalFX 立即进入独立队列，读取共享颜色并写入两个轮转的私有输出槽。显示回调在呈现队列上合成。呈现队列空闲时可以在 GPU 上等待已入队的空间超分完成。源槽等空间队列释放。输出槽丢弃时等空间队列完成，参加合成时还要等呈现队列释放。

1. 用同一 IPA 和诊断 JAR，按上面的半分辨率设置分别启动 `bilinear` 和 `spatial`。两档都加 `-Dray.m1.benchmark.warmupSeconds=60 -Dray.m1.traceHitches=true`，并保留自动隐藏 HUD。用同一存档、路线、亮度、方向、供电、VSync 和帧率上限。
2. 每轮先把设备暖到 `Fair`，再重启应用并立即进入存档，保持活动约 80 秒。用 `[M1 Hitch] thermal` 和 `[M1 Benchmark] Started` 核对正式采样前已连续处于 `Fair` 至少 60 秒，并且完整采样窗口也处于 `Fair`。中途更换热状态的日志单独保留。
3. 对照实际显示 FPS、≥25 ms 的显示间隔、`producer-wait-skipped`、`submitted-waiting-for-producer`、`spatial-slots-busy` 和 `lock-miss`。检查正式窗口仍有半分辨率交接，并记录 Vulkan `preBlitGpuP95Ms`、Metal `stage=spatial` 和 `stage=present` 的 GPU P95。保留的 `Metal GPU P95=… mode=spatial` 对同一真实帧的两个阶段 GPU 时长先求和再取 P95，涵盖完成合成的空间超分帧。两阶段的 P95 各自独立汇总。
4. 正式采样结束后，两档都在同一地点、同一视角、相同时间和天气用 iOS 截一张屏。截图保持游戏 HUD 隐藏，对照树叶、玻璃、远处栅栏和斜边。另测新建世界的存档缩略图、快速锁屏和解锁、旋转、返回游戏。后台日志应有 `owner=metal markers completed=yes` 和 `Vulkan and Metal presentation GPU work complete`。从「文件 → 我的 iPhone → Amethyst → Logs」导出 `.log`。

## MSL 4.1 真机对照

用 SideStore 为 `AmethystMSL41-unsigned.ipa` 签名并安装。探针需要 iOS 27.0 或更高版本，应用名称为 **Amethyst MSL 4.1**。打开应用后点「运行 GPU 探针」并保持前台。结束后点「分享日志」，或在「文件 → 浏览 → 我的 iPhone → Amethyst MSL 4.1」找到 `.log`。 [Xcode 27.2 构建产物](https://github.com/bp00qd-sudo/RAYLauncher/actions/runs/46238213676/artifacts/15301305075)

验收日志应包含 MSL 4.0 和 4.1 的库、计算管线与 64 个整数的 GPU 读回均为 `PASS`，两种版本的输出一致。太阳阴影源码与随启动器构建的预编译 MSL 4.1 样包均需通过库加载和管线创建，最终状态为 `status=0 interrupted=no`。太阳阴影的画面和性能由后续游戏场景验证。

2026-11-29，iPhone 16（A18，iOS 27.3 build `24C5049f`）上的 `55d8dafe` 探针通过以上检查。MSL 4.0 和 4.1 的 64 个读回值全部一致，太阳阴影库和管线均创建成功。
