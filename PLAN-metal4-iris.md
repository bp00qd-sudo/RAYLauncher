# Amethyst iOS 27 Metal 4.1 与 Iris 光影实施计划

## 1. 交付目标

同一个 Amethyst 安装通过统一的 Fabric + Sodium 基座运行两类光影。原生 `.metal4pack` 默认交付体素太阳软阴影和 MetalFX 时域超分，近景硬件光追作为按设备与负载启用的精细档。Iris／OptiFine 模式用 Vitrail 运行未修改的 **Complementary Unbound r5.9**，保留包内 TAA，以 MetalFX 空间超分替换 Vitrail 的 FSR 1.0。两类光影共用单向帧交接、HUD 合成和 Metal 呈现器。默认档优先显示真实帧，重载档只在实测满足画质和延迟门槛时启用帧生成。

| 项目 | 首版基线 |
| --- | --- |
| 主验收设备 | iPhone 16（A18、60 Hz），固定实测的 iOS 27 小版本、签名和运行时配置 |
| 补充设备 | iPhone 16 Pro（A18 Pro、最高 120 Hz），单独记录实际刷新率与档位 |
| 启动器 | 以 Amethyst-iOS `f98c413` 为接入参考，复用 Prisma `147a119` 的 SDL3／UIKit 接入 |
| 游戏与工具链 | Minecraft 26.3、Java 25、LWJGL 3.4.3、官方预编译 MoltenVK v1.4.2、Xcode 27.2、iOS 27.2 SDK、MSL 4.1 |
| 共用模组 | Fabric Loader 0.19.5、配套 Fabric API、Sodium 0.9.2、Vitrail 0.13.0-beta。CI 固定全部构建号 |
| 原生默认档 | Sodium 光栅、26.3 OIT 或通过对照的独立透明层、2-bit 稀疏体素 DDA、按 M0b 预算选择联合降噪超分或轻量遮挡滤波加普通时域超分。以 60 个真实显示帧／秒为优化目标 |
| 原生精细档 | 在默认档基础上叠加近景 Apple9 硬件光追加速结构（BLAS／TLAS），按设备能力与 48 MiB 预算上限启用。通过独立真机预算的设备可启用联合降噪超分 |
| Iris 首版档 | 原版 ZIP、包内 TAA、`MTL4FXSpatialScaler`，以包内 `LOW` 档达到第 7 节热机门槛为首版验收条件。时域超分及帧生成逐包、逐档实验验证 |

[Amethyst-iOS 基线](https://github.com/AngelAuraMC/Amethyst-iOS/tree/f98c4133c72d39e06ceac42b57cc4477c52105fc) · [Prisma SDL3 接入](https://github.com/Gsjsjzhznsz/Prisma-Minecraft-iOS-Launcher2/blob/147a119075aa3f9d83c260f9310ae5e0593fea5b/Natives/sdl3_hook.m#L924) · [Minecraft 26.3 官方清单](https://piston-meta.mojang.com/v1/packages/daeed026145a189ff7234dcd8ed5b916dc18fa9b/26.3.json) · [MoltenVK v1.4.2](https://github.com/KhronosGroup/MoltenVK/releases/tag/v1.4.2) · [Vitrail 安装矩阵](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/INSTALL.md) · [Complementary Unbound r5.9](https://modrinth.com/shader/complementary-unbound/version/w6dISYOd)

## 2. 统一运行基座与单向交接

```mermaid
flowchart LR
    subgraph JVM["Fabric + Sodium 0.9.2"]
        N["原生<br/>世界光照附件、OIT 或独立透明层、输出分辨率 3D 手持物"]
        Z["Iris<br/>Vitrail 运行原版 ZIP，导出 final"]
    end
    subgraph BR["MoltenVK 桥接"]
        E["按真实帧发布一次 Vulkan → Metal GPU 交接"]
    end
    subgraph M["libamethyst_metal4.dylib"]
        G["体素 DDA ＋可选近景硬件 RT<br/>合成无雾不透明颜色"]
        T["超分与世界合成<br/>联合档先降噪超分，再合成雾与透明"]
        S["Iris 空间超分<br/>保留包内手持物"]
        X["Iris 实验档<br/>时域超分"]
        I["按档位启用帧生成"]
        H["合成独立前景、按渲染管线合成 GUI"]
        D["CAMetalDisplayLink 独占呈现"]
    end
    N --> E
    Z --> E
    E -->|原生| G --> T
    E -->|Iris| S
    T --> H
    S --> H
    T --> I --> H
    E -. Iris 实验档 .-> X
    X --> H
    X -. 可选 .-> I
    H --> D
```

### Fabric 与原生内核

- 一套轻量 Fabric Mixin 通过 JNI 接入同一个原生库。Minecraft、Sodium 和 Vitrail 的具体注入点留在适配层。Vulkan Shim 统一 SDL3 与 LWJGL 的入口分派，并记录实际启用的 Vulkan／OpenGL 后端。
- 两种模式加载同一组模组。原生模式在启动时设置 Vitrail `enabled=false`，保留原选包，核验 `PackChoice.noPackWanted()` 和 `!PackChain.drawingPack()`，游戏使用配置的 OIT。Iris 模式启用已选择的 ZIP。首版保存跨模式选择，提示玩家关闭应用后手动重新打开。新模式在下次启动时生效。同进程切换先在标题画面验证，在渲染线程的 pass 之外重载 Vitrail，收尾上一资源代际，重置时域历史，确认只有一个帧生产者后再启用。原生模式期间由模式控制器处理 Vitrail 设置和热键的启用请求，保持两个渲染路径互斥。 [OIT 旁路](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/common/src/mc26.3/java/dev/vitrail/mixin/game/GameRendererTransparencyMixin.java#L20-L27) · [Vitrail 重载契约](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/common/src/main/java/dev/vitrail/render/PackChoice.java#L1063-L1120) · [资源生命周期](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/common/src/main/java/dev/vitrail/platform/EngineStages.java#L326-L353)
- 将 Vulkan 入口、句柄、布局、对象导出和提交确认集中在薄桥。独立的 `libamethyst_metal4.dylib` 接收 Metal 设备、纹理、缓冲、共享事件及值，以及普通相机、体素增量和 HUD 数据。由桥适配格式、颜色编码和坐标约定。Metal 内核只引用 Metal、MetalFX 与系统呈现接口，后续 RenderPearl 原生 Metal 后端可用同一帧契约接入。
- 在 `VulkanDevice.createSurface` 选择呈现实现，适配 RenderPearl 的 `configure → acquireNextTexture → blitFromTexture → present`。增强路径用离屏帧槽绕过 `VkSwapchainKHR` 创建，同一 `CAMetalLayer` 的 drawable 由 `CAMetalDisplayLink` 独占。需要恢复原呈现时排空并释放当前层，再重建视图／surface。增强路径的游戏截图从最新完成的真实 Metal 合成帧读取，采用当前游戏 HUD 显示状态。截图取 Metal 输出，UIKit 按键单独由系统合成。全景沿用专用渲染入口。
- **前后台。** 在 `willResignActive` 时立即停止 Vulkan 和 Metal 4 的新提交、暂停 `CAMetalDisplayLink` 并在渲染线程收尾已提交工作；在 `didEnterBackground` 返回前（带有限超时）确认已提交的 Vulkan 与 Metal 4 GPU 工作全部排空，避免后台 GPU 执行违规，同时保留仍在途的资源引用。回到前台时创建新的资源代际，重置时域历史，再恢复帧发布与呈现。 [Metal 后台处理](https://developer.apple.com/documentation/metal/preparing-your-metal-app-to-run-in-the-background)

### 光影包导入与启动器交互

- **统一导入入口。** 在启动器「实例设置 → 光影管理」提供统一导入按钮（调起 iOS 系统文件选择器），同时支持通过 iOS「文件」App 拖入及系统分享菜单「用 Amethyst 打开」。用 `UTExportedTypeDeclarations` 注册 `.metal4pack`，并通过 `CFBundleDocumentTypes` 声明对应文档类型。文件选择器也接收 ZIP，导入器按包内容识别 Iris 光影。玩家可直接导入原包。 [Apple 文件类型声明](https://developer.apple.com/documentation/uniformtypeidentifiers/defining-file-and-data-types-for-your-app)
- **自动识别与目录分流。** 导入器按包内结构自动分类。含 `pipeline.json` 和清单声明的 `.metallib` 或 `.metal` 入口的 `.metal4pack` 存入共享 `metal4packs/` 并校验版本与设备能力。含 `shaders/` 目录的原版 Iris／OptiFine `.zip` 原封不动复制到 `instances/<实例>/shaderpacks/`（与桌面端 Vitrail／Iris 目录一致）。内置默认样包 `amethyst.sun-shadow` 随应用附带，安装后即可直接体验。
- **状态展示与参数管理。** 光影列表分为「Metal 4 原生光影」和「Iris 光影」两个分组，直接展示当前机型经真机检测后可用的能力徽章（如 `Metal 4`、`硬件光追`、`MetalFX 降噪超分／空间超分`、`帧生成`、`包内 TAA`），不可用项灰显并说明具体原因。原生包参数、渲染比例与帧生成开关在启动器统一配置；Iris 包自身档位与特效（如 `LOW`／`MEDIUM`、云、水、阴影分辨率）继续沿用游戏内 Vitrail 光影设置界面。
- **切换规则提示。** 同模式内切换光影包支持游戏内热切（原生模式重载 Metal 4 管线并重置历史，Iris 模式沿用 Vitrail 热切）。跨模式切换（原生 ↔ Iris）在首版保存选择并提示手动重新打开应用，待标题画面同进程切换通过 M3 验收后再开放免重启切换。
- **安全启动。** 导入只登记光影包。按实例、模式、包 ID、内容哈希和档位保存验证状态与连续中断次数。开始启用或重载时原子写入唯一尝试标记。标题画面预加载期间保留标记，相关工作排空后进入无标记的空闲状态，进世界开始相关工作前重新登记。必需预热成功后，在前台累计至少 10 秒世界渲染并实际呈现 120 个不同的本代际真实世界帧，才记录验证通过并原子清除标记和中断次数。正常停用或退出在资源收尾后清除标记和中断次数。
- 下次启动时原子处理每次残留记录一次。未验证组合首次残留即隔离并进入无光影模式。已验证组合首次残留保留所选包，连续两次残留才隔离。启动器提示「上次加载未确认完成」并提供手动重试。手动重试沿用计数至验证通过。明确的编译或管线创建失败立即回退无光影。

### 跨 API 帧契约

- 查询并启用 `VK_EXT_metal_objects`。通过 `VkInstanceCreateInfo.pNext` 声明设备导出，按各对象的创建结构声明共享图像和 timeline semaphore 导出。保留已有 `pNext` 链，单平面图像按规范指定 `VK_IMAGE_ASPECT_PLANE_0_BIT`。共享附件采用单采样、持久存储和所需 usage，显式剥离 `VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT` 并避免 lazily allocated 内存（防止 MoltenVK 在 Apple TBDR 上建为 `MTLStorageModeMemoryless`），跨 pass 保留依赖的结果使用 `STORE`。 [Vulkan 导出规范](https://docs.vulkan.org/refpages/latest/refpages/source/VkExportMetalObjectsInfoEXT.html)
- **深度导出与格式适配。** 在不透明和 cutout 绘制完成、透明层覆写或手持物清除深度前保存 `solidDepth`。按 26.3 的 Reverse-Z 约定保留原值，M0a 验证深度格式和 MetalFX 候选表示，M0b 用已知远近几何核对实际投影、清除值和比较函数。非多平面的 D32 和 D32S8 导出均用 `VK_IMAGE_ASPECT_PLANE_0_BIT`，深度视图和屏障用 `VK_IMAGE_ASPECT_DEPTH_BIT`。MoltenVK 将两者分别映射为 `Depth32Float` 和 `Depth32Float_Stencil8`。联合与普通时域超分分别创建、编码验证。若直接采样的表示不适用，在 Vulkan 发布就绪前提取到已验证可用的持久共享深度纹理。体素与可选近景几何走 Java 增量上传，Metal 分配几何缓冲。 [Vulkan 导出规范](https://docs.vulkan.org/refpages/latest/refpages/source/VkExportMetalObjectsInfoEXT.html) · [MoltenVK 格式表](https://github.com/KhronosGroup/MoltenVK/blob/v1.4.2/MoltenVK/MoltenVK/GPUObjects/MVKPixelFormats.mm#L905-L906)
- 每个真实帧只发布一次最终输入。原生模式在 Vulkan 完成世界附件、透明绘制与独立手持物、准备 HUD 后发布。Iris 模式按第 4 节发布包的 `final`。桥随帧提交 ID、资源代际、纹理尺寸与编码、相机与实际投影、jitter、事件值、输入时间和时域历史状态。世界颜色、深度、手持物等数据在同一次交接中齐备。Vulkan 可以按游戏自身需求分批提交，最后一次发布帧输入的提交负责发出就绪信号。
- M0a 固定 MoltenVK `MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=1`。渲染线程在 `vkQueueSubmit`／`vkQueueSubmit2` 成功返回并确认底层 Metal 命令已提交后，立即把消费命令及 `waitForEvent` 排入 Metal 4 队列。GPU 等待导出的 `MTLSharedEvent` 后访问帧资源。用生产方成功完成后才提交消费方的方式作为 M0a 诊断开关。 [同步提交配置](https://github.com/KhronosGroup/MoltenVK/blob/v1.4.2/Docs/MoltenVK_Configuration_Parameters.md#mvk_config_synchronous_queue_submits) · [MoltenVK 提交实现](https://github.com/KhronosGroup/MoltenVK/blob/v1.4.2/MoltenVK/MoltenVK/GPUObjects/MVKQueue.mm)
- Vulkan 为每个共享槽创建两个 timeline semaphore 并导出各自的 `MTLSharedEvent`，分别记录单调递增的就绪值和释放值。Metal 最后一次读取共享输入后发出释放信号，Shim 将释放 semaphore 和对应值加入下一次复用该槽的 Vulkan 提交等待列表，等待范围覆盖该槽的首次写入。`VkImportMetalSharedEventInfoEXT` 用于由 Metal 创建事件的架构，本计划采用 Vulkan 导出。需留到显示阶段的手持物或 HUD 资源在释放前复制到 Metal 自有槽位，GPU 拷贝计入开销。帧内交接拓扑始终是 Vulkan → Metal。真实输出和生成输出使用 Metal 自有槽位。提交出错、超时或重建时暂停旧代际，保留在途引用直至实际完成。无法确认旧队列退出时停止增强会话并提示玩家手动重新打开应用。任何 GPU 完成值都由实际完成工作的生产方推进。 [MoltenVK 共享事件实现](https://github.com/KhronosGroup/MoltenVK/blob/v1.4.2/MoltenVK/MoltenVK/GPUObjects/MVKSync.mm)
- Metal 4 用少量 `MTLResidencySet` 管理共享附件、静态资源、动态体素及可选 RT，加减成员后 `commit()` 并附到使用队列或命令缓冲。各计算／渲染 pass 用屏障或 `MTLFence` 覆盖读写依赖，跨队列用事件。纹理、drawable 和命令分配器由在途帧持有到最后一次 GPU 使用结束。 [驻留管理](https://developer.apple.com/documentation/metal/mtlresidencyset) · [资源同步](https://developer.apple.com/documentation/metal/resource-synchronization)

## 3. 原生光影、透明层与分层几何

- **包格式与编译。** `.metal4pack` v1 的 `pipeline.json` 声明包 ID、着色入口、能力与公开参数。可声明预编译的 iOS `.metallib`、包内 `.metal` 源码入口或两者。优先加载 `library`，二进制缺失、加载失败或无法创建所需兼容管线时，用 `MTL4LibraryDescriptor.source` 和 `MTL4Compiler` 在加载阶段异步编译 `source`。编译并发和峰值计入第 5 节预算。运行时 `MTLLibrary` 在进程内复用。跨启动缓存源码和反射数据，并对成功创建的管线用启用 `CaptureBinaries` 的 `MTL4PipelineDataSetSerializer` 写入归档，通过 `MTL4Archive` 查找。缓存键含包内容哈希、入口及编译选项、设备、系统版本与渲染器接口版本。归档失效时重新编译。 [Metal 源码描述符](https://developer.apple.com/documentation/metal/mtl4librarydescriptor/source) · [管线归档序列化](https://developer.apple.com/documentation/metal/mtl4pipelinedatasetserializer) · [归档查找](https://developer.apple.com/documentation/metal/mtl4compilertaskoptions/lookuparchives)

  ```json
  {
    "formatVersion": 1,
    "id": "amethyst.sun-shadow",
    "library": "lighting.metallib",
    "source": "lighting.metal",
    "requires": [],
    "lighting": "amethystSunShadow"
  }
  ```

  默认体素包由渲染器检查 Metal 4 计算与对应 MetalFX 能力。使用硬件光追的原生包或近景精细档在 `requires` 中声明 `"rayTracing"`，项目以 Apple9 为硬件精细档基线，结合 `device.supportsRaytracing` 和 A18 实际构建与求交结果启用。包加载失败时使用同一 Sodium 基座的完整世界输出和可用的 MetalFX 路径。 [A18 硬件光追](https://www.apple.com/newsroom/2024/09/apple-introduces-iphone-16-and-iphone-16-plus/)

- **Sodium 光照附件。** 由本项目的版本化 Mixin 和着色变体接入 Sodium 0.9.2 地形与 cutout，以及游戏的不透明实体和方块实体管线。轻量路径输出线性 `base`（间接光、方块光、自发光）、`sunDirect` 两张颜色附件和 `solidDepth`。联合路径再提供未受光的漫反射反照率、有符号世界空间法线、含 Fresnel 的镜面反照率和线性粗糙度，初估合计 4–5 张颜色附件和一张深度。M0b 原型至少覆盖地形、cutout、实体和方块实体各一条真实绘制路径，测量打包、独立动态覆盖或速度缓冲，以及持久化写回的成本。某类材质无法分离太阳直光时把其无雾颜色写入 `base`，`sunDirect` 写 0。沿用 alpha test，并随帧保存雾参数及需要的区块淡入权重。
- **光照与雾。** 由 `solidDepth` 和实际投影重建受光点。深度恰为已验证的清除值（预期为 0）且对应背景时，透传天空颜色。有效像素沿抖动后的太阳方向每像素发出一条射线，将可见性作用在 `sunDirect`，再与 `base` 相加形成无雾不透明颜色。联合降噪超分完成后，将输出像素中心按当帧有效视口和投影抖动映射到输入，最近邻读取 `solidDepth`。用所选输入像素中心和同帧逆投影重建雾距离，再应用原版球形环境雾、柱形视距雾和区块淡入，保留原版混合顺序。M0b 验证近景与天空贴边。M2 对照全分辨率原版，检查树叶、远近遮挡边界及完整抖动周期中的雾环和闪烁，覆盖地下、水下和无雾场景。
- **透明层。** 导出 26.3 OIT 的颜色累积、透射率所需系数和深度边界。恢复覆盖、纯加法贡献、原有深度测试和最近透明深度。透明表面沿用各片元的原版雾，云保留自身的 alpha 衰减。联合路径在不透明背景完成雾合成后按透射率叠合。RT 始终读取 `solidDepth`。关闭 OIT 时，独立透明附件保留原有排序、混合和深度语义。读取已合成颜色或解析深度的后续阶段由 Metal 继续处理，包括实体描边、3D HUD／gizmo 深度集成和观察者后处理。对无法等价拆分的组合，用 Sodium 完成整帧世界图并单向交接，当前组合停用原生阴影并按需重置历史。M0b 对照 OIT 开关、水、交叠玻璃、粒子、加法混合及后续深度消费者。 [Minecraft 26.3 OIT](https://www.minecraft.net/en-us/article/minecraft-java-edition-26-3)
- **体素主层。** Fabric Mixin 在 `LevelChunkSection` 加载、方块变化和卸载时合并增量，通过 JNI 批传给 Metal。第一级稀疏表定位区块段并跳过空段，第二级用 2-bit 分别存空气、实心、树叶、半透明。单个 `16×16×16` 区块段的编码为 1 KiB。以当前加载视距和显式射线距离为边界，对加载范围以外按初始可见性处理。树叶使用近似透过率或稳定随机覆盖，半透明材料用保守分类。默认粗体素对楼梯和半砖跳过整格遮挡，近处用屏幕空间接触阴影补可见细节。验收近处轮廓、屏幕外漏影及精细档过渡。
- **近景硬件光追精细档。** 导入声明 `"rayTracing"` 的原生光影包或开启精细档时，按硬件光追能力检查启用。距相机约 2–3 区块由方块形状生成局部三角形网格，通过 `MTL4PrimitiveAccelerationStructureDescriptor`、`MTL4InstanceAccelerationStructureDescriptor` 与 `MTL4ComputeCommandEncoder.build(...)` 构建 BLAS／TLAS；实例矩阵使用相机相对坐标，按脏区块限量更新。MSL 着色器直接调用 `metal::raytracing::intersector<triangle_data, instancing>` 对 `instance_acceleration_structure` 求交，所有 BLAS、TLAS 与几何缓冲显式注册进 `MTLResidencySet`，并在 `BLAS 构建 → TLAS 构建 → 光线求交` 间编码显式 Metal 4 `barrier`。以明确的射线距离区间在近景硬件光追与远景体素 DDA 间分工，测试边界过渡与重复遮挡。近景加速结构、几何和 scratch 合计初始封顶 48 MiB，超出就缩小半径或回退到 DDA。程序化 AABB 需单独接入求交函数或显式候选检测，随精细镜面的 Sodium 顶点解码和 GI 一起留到后续评估。 [Apple 光追示例](https://developer.apple.com/documentation/metal/accelerating-ray-tracing-using-metal)

## 4. Iris／OptiFine 光影包

1. **保留原 ZIP 的渲染图。** 依照 Vitrail 路径编译和调度包内阴影、G-buffer、历史、多阶段合成和 `final`。包内处理的 `gbuffers_hand`／`gbuffers_hand_water` 及其后处理留在世界颜色，公共合成器添加 HUD 和准星。Chloride 沿用上游可选依赖。 [安装说明](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/INSTALL.md) · [兼容性说明](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/docs/compatibility.md)
2. **替换上采样。** 在 `RenderScale.endWorld` 取得上采样前的 `final`，保留包内 TAA、帧尾清理、窗口尺寸恢复和 HUD 切换。去掉同帧的 FSR 1.0 放大与锐化。未创建缩放目标时从全分辨率帧尾交接。用调试标记核对实际超分次数。 [26.3 缩放入口](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/common/src/mc26.3/java/dev/vitrail/mixin/GameRendererScaleMixin.java) · [缩放实现](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/common/src/main/java/dev/vitrail/render/RenderScale.java)
3. **真机加载和实验档。** 复用 `FamilyWarmup` 预热，限制编译并发，按设备和驱动、包哈希、预设与管线缓存 UUID 管理缓存。实际跑完整 Complementary ZIP，并按第 7 节核对首版 `LOW` 档的真实帧门槛。实验时域档须验证包内 TAA 和 jitter 的切换、与 `final` 对齐的深度与速度，以及水、体积云、动态物体和手持物的稳定性。通过画质与延迟测试的包和预设才开放对应功能。 [Vitrail 管线预热](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/common/src/main/java/dev/vitrail/render/FamilyWarmup.java)
4. **软件光追 Iris 包与硬件 RT 增强边界（M4／后续）。** 依赖 Geometry Shader（`.gsh`）做场景体素化的传统光追 Iris 包受限于 Apple Metal 与 MoltenVK 硬件能力，不列入支持范围。不依赖 `.gsh` 的软件体素光追包（如部分新版 Rethinking Voxels、SEUS PTGI HRR）取决于 Vitrail 上游对 Compute Shader、SSBO 与 3D Storage Image 的完善度及 A18 算力／内存余量，放到 M4 按实测另行评估。后续计划为开源 Iris 光影预留读取 Metal 4 RT 阴影／反射贴图的扩展纹理接口，以替换包内高开销的 Shadow Pass。

## 5. MetalFX、合成与显示调度

### 原生降噪超分

- 用 `MTL4FXTemporalDenoisedScaler` 处理 1spp 太阳遮挡合成后的带噪、线性的无雾不透明颜色。除颜色、深度与运动矢量外，描述符对应的必需输入包括无噪漫反射反照率、含 Fresnel 的镜面反照率、有符号世界空间法线和线性粗糙度。Sodium 与实体材质适配器从材质提供这些数据，并为缺少镜面材质数据的着色器定义漫反射、镜面与粗糙度回退值，核对常见材质的噪声和边缘。`colorTexture` 取 `base + sunDirect × visibility`。按每帧设置 `worldToViewMatrix`、`viewToClipMatrix`、jitter、运动尺度、Reverse-Z 和 `shouldResetHistory`。按候选路径验证降噪强度遮罩和 `reactiveMaskTexture`，透明叠层按下文的合成顺序验证。 [降噪超分输入](https://developer.apple.com/documentation/metalfx/mtlfxtemporaldenoisedscalerbase) · [Apple 示例](https://developer.apple.com/videos/play/wwdc2025/211/?time=1292)
- 颜色、深度、材质、动态标记和运动矢量对齐至同一输入分辨率、有效区域及相机。用当前像素到上一帧的矢量，按输入像素设 `motionVectorScaleX/Y`。静态区域按深度与无 jitter 前后相机矩阵重投影，实体只有在能可靠关联前后帧几何与变换时才写入速度。其余实体及缺少有效速度的水、粒子以动态覆盖处理，按实际画质跳过相关帧对的插帧。尺寸、代际或相机跳切时重置。联合档超出第 7 节预算或画质验收失败时，默认用轻量 2×2／深度双边遮挡滤波加 `MTL4FXTemporalScaler`。轻量路径从 `base`、`sunDirect` 和 `solidDepth` 构建着色，另供超分所需速度和可选动态遮罩。用 `reset` 管理普通时域历史，保持一次 Vulkan → Metal 交接。
- 原生光照优先用线性 `RGBA16Float`。原版 SDR 合成与呈现一次转换到 sRGB。采样 `RGBA8Unorm_sRGB` 使用硬件解码，确认是 sRGB 编码的非 sRGB UNORM 输入才显式解码，写 sRGB render target 则由硬件编码，避免把已 gamma 编码数据装在普通 `RGBA8Unorm` 纹理中送入时域超分。真正的 HDR 输出在降噪超分后做色调映射。Iris 空间超分按实际颜色编码选用 perceptual 或 linear 模式。M0a 分别查询 `supportsMetal4FX`，创建、编码并用色阶核对每种实际尺寸、纹理格式、usage 和转换路径。
- **透明边缘验证。** M0b 同时试验三条路径。联合档先放大无雾不透明颜色，再合成不透明雾，沿用雾效的像素中心映射，以深度引导的上采样把 OIT 合成到同一输出分辨率。并行试验 `transparencyOverlayTexture` 的线性 RGBA 输入，核对预乘约定、零覆盖加法贡献及与不透明雾的顺序。只有保持无雾降噪、独立雾深度和一次透明合成时才启用该输入。轻量档优先在输入分辨率完成不透明雾和 OIT 解析，再走普通时域超分，并用 `reactiveMaskTexture` 标记水面、玻璃、粒子及覆盖变化。用高分辨率原版作参考，检查移动边缘的锯齿、黑边、亮边、拖影和深度次序。选定路径每帧只合成一次透明，帧生成前提供完整世界颜色。透明运动不满足帧生成画质时跳过该帧对。 [MetalFX 透明叠层](https://developer.apple.com/documentation/metalfx/mtlfxtemporaldenoisedscalerbase/transparencyoverlaytexture)

### 帧生成与呈现

- iPhone 16 默认以真 60 帧为目标。热机后持续错过显示截止时间时先降低画质，仍无法稳定呈现则锁定真 30 帧。仅对已通过画质和延迟验收的档位启用帧生成。重载预设或 A18 Pro 高刷新场景以 30→60、60→120 做 A/B 测试，按持续帧时间、生成成功率和延迟启用，并设置切回阈值与滞后，避免档位反复切换。热机时优先降近景 RT 半径或关闭精层，再调阴影采样距离、场景渲染比例或 Iris 预设。生成迟到、历史无效或菜单打开时，直接呈现最新就绪真帧。
- `MTL4FXFrameInterpolator` 使用相邻完整世界颜色和输出尺寸，使用输入尺寸的深度与运动矢量，生成目标用私有存储。验证联合降噪超分器与普通时域超分器各自的 `scaler` 绑定。逐帧设置 `nearPlane`、`farPlane`、垂直 `fieldOfView`（随疾跑、拉弓、望远镜等状态动态更新）、`aspectRatio`、`depthReversed`、jitter、运动尺度、真实帧间隔 `deltaTime` 和历史重置。跳过编码或发生时域不连续时重建历史，连续编码时 `prevColorTexture` 对应上次编码的当前颜色。 [插帧描述符](https://developer.apple.com/documentation/metalfx/mtlfxframeinterpolatordescriptor) · [联合降噪和插帧](https://developer.apple.com/videos/play/wwdc2025/211/?time=1498)
- **原生手持物。** 按超分输出分辨率渲染到独立颜色与深度目标；手持物深度仅在 Vulkan 侧作瞬态／Memoryless 附件不导出，仅导出带覆盖率与预乘透明度的颜色纹理供 Metal 合成。半透明物品保留原混合顺序，水、火和依赖底色的视效按原阶段走对应深度与底图。原生真帧 `N` 合成自身手持物，中间帧 `N-0.5` 复用 `N-1`。槽位保留到帧对出队且最后一次 GPU 读取完成。Iris 手持物随 ZIP 的输出交接。
- **GUI 合成。** 单向交接下划分明确执行侧：纯 Alpha 覆层（普通透明 GUI、南瓜、细雪、望远镜、屏幕火焰及菜单内容）合并进至多 1–2 张离屏透明层；依赖世界底图或特殊目标色混合的屏幕视效（菜单高斯模糊、暗角乘法暗化、反胃／传送门扭曲、反色准星和攻击提示）由 Metal 4 合成器按帧元参数或独立掩码在超分后的实际输出上直接执行并保持原顺序，Vulkan 侧跳过对应后处理。在 26.3 核对南瓜、细雪、望远镜、传送门和反胃的阶段与混合状态。3D HUD／gizmo 深度和观察者后处理保持第 3 节的依赖。M1 用亮暗背景、叠加效果和菜单开合对照原版。 [Mojang 26.3 客户端](https://piston-data.mojang.com/v1/objects/e877b6a07acd633fb3bb475002175cec036e7b87/client.jar)
- 初始用 `CAMetalDisplayLink.preferredFrameLatency = 1.0`，以 `2.0` 做诊断对照。用 `targetTimestamp` 判断能否调用 `present()`，记录 `targetPresentationTimestamp` 和实际 `presentedTime`。队列对 drawable 依次等待、提交、发信号并调用一次 `present()`。每对真帧最多插入一帧，最多保留一个待显示帧对。两帧能赶上各自的截止时间时先显示中间帧，再显示当前真帧。额外显示等待计入输入延迟。真实触控界面带 UIKit 虚拟按键时的合成等待按第 7 节实测。 [首选帧延迟](https://developer.apple.com/documentation/quartzcore/cametaldisplaylink/preferredframelatency) · [显示截止时间](https://developer.apple.com/documentation/quartzcore/cametaldisplaylink/update/targettimestamp) · [drawable 信号](https://developer.apple.com/documentation/metal/mtl4commandqueue/signaldrawable(_:))
- **ProMotion。** 在 `Info.plist` 启用 `CADisableMinimumFrameDurationOnPhone`，在 iPhone 16 Pro 用 `CAMetalDisplayLink.preferredFrameRateRange` 请求最高 120 Hz。按实际回调和 `presentedTime` 核对有效刷新率，实际节奏达不到时采用已验证的 60 Hz 节奏。 [Apple ProMotion 配置](https://developer.apple.com/documentation/quartzcore/optimizing-iphone-and-ipad-apps-to-support-promotion-displays)

### iOS 27 运行时与内存

M0a 固定 iOS 小版本、Java 25 构建、签名、已安装 entitlement 和可用 JIT 环境。沿用 Amethyst 在 iOS 26 的 `-XX:+MirrorMappedCodeCache` 配置并验证代码缓存、唯一 Mixin 适配层、JNI ABI 及实际 Vulkan 后端。发布记录注明经真机验证的配置。 [Amethyst Java 启动代码](https://github.com/AngelAuraMC/Amethyst-iOS/blob/f98c4133c72d39e06ceac42b57cc4477c52105fc/Natives/JavaLauncher.m#L263-L274)

| MiB，初始预算 | 原生模式 | Iris 模式 |
| --- | ---: | ---: |
| Java 堆上限（`-Xmx`） | 1,280 | 1,536 |
| JVM 非堆、JIT 和线程栈 | 384 | 384 |
| Java direct、JNI 暂存等堆外缓冲 | 128 | 192 |
| 其他原生库和游戏资源 | 256 | 256 |
| 公共帧槽、MetalFX、手持物、HUD 和 drawable | 192 | 192 |
| 模式专用附件和常驻管线 | 192 | 384 |
| 体素索引、位图和 CPU/GPU 更新空间 | 16 | 0 |
| 着色器和管线编译峰值增量 | 128 | 256 |
| 默认档合计（含编译峰值） | 2,576 | 3,200 |
| 可选近景 RT 的额外上限 | 48 | 0 |
| 启用精细档时的合计 | 2,624 | 3,200 |

体素的 5 MiB 是固定路线的稀疏 GPU 位图与索引目标。以 8 区块为半径、17×17 列、每列 24 个区块段估算，原始全量位图约 6.77 MiB。固定路线若可跳过约 35% 空段且索引占用不超过 0.5 MiB，则两者合计约 4.90 MiB。记录实际空段率、常驻与更新峰值，再校准 16 MiB 总预算。iOS 统一内存的共享分配只计一次。按计划支持的安装方式核验最终签名和运行时内存 entitlement，测量冷热加载、编译并发、进程物理占用、`os_proc_available_memory()` 和 Jetsam 记录。可安装两种签名时，分别记录带与不带 entitlement 的同条件结果。384 MiB 为初始工程余量。 [内存 entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.increased-memory-limit) · [进程可用内存](https://developer.apple.com/documentation/os/os_proc_available_memory)

## 6. 里程碑与发布范围

| 里程碑 | 工程内容 | 验收条件 |
| --- | --- | --- |
| M0a 真机可行性 | 固定 Fabric／Sodium／Vitrail、JNI 与 MoltenVK。在目标签名下验证可用的 iOS Java 25，确认 Minecraft 26.3 实际以 Vulkan 进世界。验证同一设备的纹理导出和共享事件双向同步 | 用合成输入在 A18 分别创建、编码并验证空间、普通时域、联合降噪超分和帧生成。覆盖帧号、已知颜色、深度格式、跨帧释放和丢失提交。Java、Vulkan 或共享桥失败时暂停增强链路，保留当前可用的原启动或原呈现。联合降噪失败时选普通时域，插帧失败时保持真帧。空间超分失败时可用 Vitrail 自带 FSR，待增强路径验证通过后再进入其首版支持表 |
| M0b 渲染原型 | 以 M0a 的可行路径测试实际深度、雾边界、OIT、透明边缘和 Sodium／实体 MRT。对照流水线与等待完成诊断开关 | 验证深度清除值、投影和比较函数，确认一次帧内发布及跨帧槽位释放。按第 7 节 4.5 ms／1.5 ms 热机闸门锁定默认路径。超限时采用轻量遮挡滤波加普通时域超分。两种时域路径均不可用，或共享桥不稳定时，重新评估原生增强档的首版范围 |
| M1 公共呈现 | 交付单向共享呈现、空间超分、输出分辨率手持物与 GUI 合成、真实帧截图、导入和安全启动 | 核对独占 drawable、真实帧 ID、安全区与触控映射。对照亮暗背景、覆盖效果、菜单模糊、截图和 UIKit 按键层。验证标题画面空闲和预热期间上划退出、首次残留、已验证组合连续两次残留，以及观察达标后清零 |
| M2 原生包 | 按 M0b 结论先交付几何、光照附件、深度、速度和动态覆盖，再接入通过 M0a 验证的时域超分。真实时域链路稳定后单独验收帧生成 | 对照地形、实体、雾环、透明边缘和后续深度消费者。核对源码回退、冷／暖归档、体素峰值和运动覆盖。近景硬件光追精细档独立验收，启用时通过 48 MiB 上限及过渡测试 |
| M3 Iris 首版 | 完整运行原版 Complementary ZIP，在相同模组安装下切换路径 | 验证导入、包内 TAA、一次空间超分、手持物及编译缓存，通过第 7 节的画质、真帧性能和内存验收。标题画面同进程切换通过资源代际、呈现队列和 Vitrail 旁路验证后开放 |
| M4 扩展兼容 | 适配 26.4、更多 Iris ZIP、无 `.gsh` 软件光追 Iris 包评估、开源 Iris RT 贴图注入、高精反射与 GI，评估 RenderPearl 原生 Metal 后端 | 候选版本通过静态检查、真机启动和两类模式画面回归。是否替换底层由 MoltenVK 开销实测决定 |

首版验收 M0a 至 M3 的默认体素原生档与原版 Complementary 的空间超分档，以及同一安装下的光影导入与模式切换。近景硬件光追精细档、帧生成和标题画面同进程切换达到各自门槛后按设备或预设开放。

M0b 首轮保留原 Vulkan 交换链，使用两组持久导出纹理。先在 OIT 开启且光影关闭的场景拷贝 `solidDepth` 和世界颜色，按 `baseline`、`pipeline`、`wait` 对照。基线深度按实际附件选择，固定版 Minecraft 26.3 主目标是 D32。双槽、Reverse-Z 和后台排空真机通过后，再接入轻量阴影与普通时域 2×。完整交接步骤和日志位置见 [真机操作](metal4/README.md#m0b-真实帧交接)。

## 7. 性能与画质验收

主验收用 iPhone 16 60 Hz、横屏 `936×432 → 1872×864` 精确 2× 超分、视距 8 区块和固定相机路线，另跑区块频繁更新与高密度水、玻璃、树叶场景。把 `1872×864` 一次等比映射到实际 drawable，最终采样计入耗时和画质统计。世界画面使用完整内容视口。可交互 HUD 与 UIKit 按键避让安全区，触控坐标使用同一视口映射。M0a 将 `852×393 → 2556×1179` 作为独立 3× 超分器倍率上限探测，按具体超分器的倍率、格式和尺寸创建并编码验证；因 `393` 为奇数高度，若后续引入原生半分辨率或 `2×2` 滤波路径须改用偶数对齐尺寸。固定亮度 50%、室温 23 ± 2 °C 和供电状态，关闭低电量模式与自动亮度。连续跑 30 分钟，统计最后 10 分钟 P50／P95／P99，冷启动编译另计。120 Hz 数据在 iPhone 16 Pro 单列。 [iPhone 16 规格](https://support.apple.com/en-us/121029) · [iPhone 16 Pro 规格](https://support.apple.com/en-us/121031) · [MetalFX 倍率查询](https://developer.apple.com/documentation/metalfx/mtlfxtemporalscalerdescriptor/supportedinputcontentmaxscale(device:))

| 测量项 | 方法与目标 |
| --- | --- |
| 单向 GPU 交接 | 同一 Sodium Vulkan 场景、同尺寸对照原呈现和共享呈现。帧内记录一次 Vulkan → Metal 数据发布，单列跨帧槽位释放。GPU 交接增量 P95 ≤ 1 ms 为优化目标，CPU 编码、事件排队和显示等待分别记录 |
| A18 默认档闸门 | 同路线热机，分别对照两颜色附件与完整材质 MRT 的 GPU 写入和 `STORE`，固定分辨率及 OIT 设置，单记带宽与附件读取。联合降噪超分 GPU 时间 P95 超过 4.5 ms，或完整材质 MRT 相对双颜色附件的增量 P95 超过 1.5 ms 时，默认切到轻量遮挡滤波加普通时域超分。联合路径留给独立通过画质和设备预算的精细档或 A18 Pro。两个数值是 M0b 的初始工程预算 |
| 原生默认档的真实帧吞吐 | 分拆 Sodium、MRT／OIT、DDA、接触阴影、所选超分、雾和显示。真帧就绪 12–16 ms 和每秒约 60 个真实显示帧为优化目标。报告真实、重复和错过截止时间的帧数 |
| 原生重载档的帧生成 | 30→60 在 A18 上以真帧就绪 P95 ≤ 26 ms 起测，目标每秒至少 29.7 个新真帧、59.4 个新显示帧。同步记录「输入到首次可见响应（含生成帧）」与「完整到位响应（对应真帧 N 上屏）」：首次可见响应 P95 ≤ 100 ms，较同样锁定 30 个真帧／秒并关闭帧生成的 P95 增量 ≤ 16.7 ms。60→120 用实际截止时间另测 |
| Iris 首版性能 | 原版 Complementary `LOW`、场景宽高各为输出的 50%、包内 TAA 加空间超分。iPhone 16 连续跑 30 分钟，取最后 10 分钟。真实帧从开始绘制到完成可呈现画面的 P95 ≤ 33.3 ms，实际显示的新真帧 ≥ 29.7 帧／秒。对照 Vitrail 自带 FSR 1.0 的画质与耗时。未达门槛时定位瓶颈，达标后进入首版支持表 |
| 生命周期 | 验证导入、切包、切模式、区块变化、旋转、前后台及内存压力，记录冷热编译、进程占用及 Jetsam 证据 |

主测输入固定为导电触控笔在同一屏幕区域进行可重复滑动。用高速摄影记录物理滑动起点和固定世界区域的首次可见变化，再分辨对应的首张真实响应帧。保持手势距离、速度、相机、渲染档位及热状态一致，采样覆盖不同 VSync 相位。按 UIKit 虚拟按键层显示／隐藏做 A/B，保持游戏触控映射一致。以 `preferredFrameLatency = 1.0` 为主设置，判断实际触控界面能否达标。有线或蓝牙输入仅在独立对照组测量。

统一 `UITouch.timestamp`、UIKit 回调、Java 消费、GPU 事件和非零 `presentedTime` 的时间基准，区分触控采样、事件交付和屏幕刷新。光学端点取世界像素，UIKit 光标和按键动画只用于诊断。记录真假帧 ID、呈现截止时间、热状态、体素与 RT 占用、堆外和编译峰值及降级原因。保留无光影 Sodium 与 OIT 对照画面。 [Amethyst UIKit 光标](https://github.com/AngelAuraMC/Amethyst-iOS/blob/f98c4133c72d39e06ceac42b57cc4477c52105fc/Natives/SurfaceViewController.m#L521-L544) · [触控时间戳](https://developer.apple.com/documentation/uikit/uitouch/timestamp)

## 8. CI、版本演进和已有证据

- **CI。** 在 GitHub Actions `xcode-27` 上选择 Xcode 27.2 和 iOS 27.2 SDK。使用 iOS 27.0 部署目标构建启动器及自建运行时，打包官方 MoltenVK 和 MSL 4.1 内置样包。校验 IPA 的 `arm64`、最低系统版本、打包的 Vulkan Shim、原生依赖和签名权限。
- **版本维护。** 按 Minecraft、Sodium 和 Vitrail 版本维护 Mixin 钩子、区块事件和帧附件契约。既有静态检查显示 26.4-pre-2 的 `VulkanDevice.createSurface` 新增布尔参数，Vitrail 0.13 的 26.3 构建声明上限为 `<26.4`。后续 RenderPearl 原生 Metal 后端负责提供相同帧契约和兼容的 Iris 上游路径，先按瓶颈实测与回归结果立项。 [26.4-pre-2 官方清单](https://piston-meta.mojang.com/v1/packages/c065b489e743461297dacc2c323dad80036a9d69/26.4-pre-2.json) · [Vitrail 安装矩阵](https://github.com/avpbynf/vitrail-shaders/blob/v0.13.0-beta/INSTALL.md)
- **既有 Windows 验证记录。** Apple Metal Developer Tools 已将太阳遮挡测试编译成 iOS 26 `.metallib`。Complementary Unbound r5.9 的 `gbuffers_terrain`、`shadow`、`deferred1`、`composite7` 和 `final` 经 Vitrail 0.13 展开与翻译，再用 26.3 随附版本的 shaderc 和 SPIRV-Cross 生成 iOS MSL。五个 Pass 的顶点和片段已分别链接为 iOS 26 `.metallib`。探针对各阶段使用不同入口名，并抑制了两处片段着色器的未使用变量告警。
- **待验收。** 当前工作区保存计划文档。接入依据为公开基线和既有离线编译记录。跨 API 同步、Sodium 的 MRT 与 OIT 接入、联合降噪、Iris 整包、热机帧率和内存由 M0a 至 M3 的 iPhone 16 测试确认。
