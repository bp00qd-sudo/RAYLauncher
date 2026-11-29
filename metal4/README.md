# Metal 4 与 Iris 开发验证

启动器基线为官方 Amethyst-iOS `f98c413`。当前可构建独立 M0a 探针、Minecraft 26.3 Fabric 诊断模组和原生太阳阴影样包。启动器的实例设置可导入 Metal 4 和 Iris 光影包。

## 构建

GitHub Actions 的 **Metal 4 M0a** 工作流在 Xcode 26.2 和 Gradle 9.8.2 下构建。也可在 macOS 上执行以下命令。

```sh
bash scripts/select_xcode_26_2.sh
python3 scripts/m0a_baseline.py --download depends/m0a
bash metal4/m0a/build_ios.sh artifacts/m0a depends/m0a/MoltenVK-ios.tar
bash metal4/build_ios.sh artifacts/metal4
gradle -p metal4/fabric check build
```

为官方启动器构建 iOS IPA 时，将 `METAL4_DIST_DIR` 指向上一步的 `artifacts/metal4` 绝对路径。启动器会打包 JNI 诊断 dylib 和内置样包。

## 真机验收

用目标签名在 iPhone 16 上安装独立探针 IPA，分别运行 MetalFX、Vulkan 流水提交和 Vulkan 等待完成。每次运行会把 UTF-8 `.log` 写入应用的 Documents。可在「文件 → 浏览 → 我的 iPhone → Amethyst M0a」找到日志，或在探针界面点「分享日志」导出文件。探针验证 2×／3× 超分、颜色与深度读回、槽位释放和缺失提交。报告记录 iOS 小版本和设备型号，验收记录另附签名方式。

2026-11-29，iPhone 16（A18，iOS 27.3 build `24C5049f`），SideStore 自签，探针 0.2（`c47f4bc6`，iOS 26.2 SDK）。三份 Documents 日志均以 `status=0 interrupted=no` 结束。Vulkan 两种提交模式均通过六帧、两槽及 D32／D32S8 读回。流水模式验证了槽位复用等待 Metal 释放，两种模式的模拟提交失败均未推进计数器。MetalFX 的五条 2× 路径及 3× 色阶检查通过。联合降噪 2× 的独立 GPU 样本为 15.040–22.704 ms。游戏内热机 P95 等待 M0b 测量。 [探针构建](https://github.com/bp00qd-sudo/RAYLauncher/actions/runs/46232287524)

Minecraft 26.3 需要 iOS arm64 的 LWJGL 3.4.3 原生绑定及 SDL 3.4.14／UIKit 接入。官方启动器基线仍使用 GLFW。Prisma 的 SDL3 集成是参考，其打包版本为 LWJGL 3.4.1。3.4.3 的 `MemoryUtil` 初始化依赖旧 iOS dylib 缺少的 JNI 导出，`Upcalls` 也需要重新移植。因此待完整运行时可用后，再用固定的 Fabric、Sodium 和 Vitrail 版本进世界，采集 Fabric 诊断日志中的实际图形后端、Java、LWJGL 和模组版本。

游戏内 Vulkan 帧发布、独占 Metal 呈现、Native MRT 与 Iris `final` 交接待实现。安全启动状态机的单元测试覆盖尝试残留、隔离规则和真实帧计数，实际游戏呈现与前后台事件仍待接入。

## MSL 4.1 真机对照

用 SideStore 为 `AmethystMSL41-unsigned.ipa` 签名并安装。探针需要 iOS 27.0 或更高版本，应用名称为 **Amethyst MSL 4.1**。打开应用后点「运行 GPU 探针」并保持前台。结束后点「分享日志」，或在「文件 → 浏览 → 我的 iPhone → Amethyst MSL 4.1」找到 `.log`。 [Xcode 27.2 构建产物](https://github.com/bp00qd-sudo/RAYLauncher/actions/runs/46238213676/artifacts/15301305075)

验收日志应包含 MSL 4.0 和 4.1 的库、计算管线与 64 个整数的 GPU 读回均为 `PASS`，两种版本的输出一致，太阳阴影的 MSL 4.1 库和管线均为 `PASS`，且最终状态为 `status=0 interrupted=no`。太阳阴影的画面和性能由后续游戏场景验证。
