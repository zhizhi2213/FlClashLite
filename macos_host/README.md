# macOS 轻量模式 (FlClashLite)

本分支基于上游 [concord-net/FlClash](https://github.com/concord-net/FlClash) 做了最小化扩展，为 macOS 提供类似 Clash Verge Rev 的原生轻量模式：关闭主界面后彻底销毁 Flutter/Skia/Metal 进程释放内存，代理核心与菜单栏全程常驻不断网。

## 架构概览

```text
FlClashLite.app
└── Contents/
    ├── MacOS/FlClashHost          # 极简 Swift AppKit 宿主 (~470KB, LSUIElement)
    │   ├── 托管唯一持久 FlClashCore 连接 (concord-ipc/1 双向 HMAC-SHA256)
    │   ├── JSON-RPC 2.0 帧级多路复用 Broker (字节级零拷贝 id 改写)
    │   ├── UI 断连自动发送 $/cancel 清理实时订阅
    │   ├── 持久化 last_session.json 支持开机无 UI 静默冷启动
    │   └── 原生 macOS 菜单栏、单例唤醒、自动轻量定时器、关机系统代理还原
    └── Helpers/
        ├── FlClashCore            # 原版 Concord 核心（0 行改动）
        └── FlClashUI.app          # 最小改动版 Flutter UI（按需启停）
```

## 新增与改动位置

- `macos_host/`：零外部依赖的 SwiftPM 原生宿主工程与端到端测试。
- `scripts/package_macos_lite.sh`：一键编译并合包为单包 `dist/FlClashLite.app`。
- `lib/core/desktop/host_broker.dart` 及 10 处轻量接入点（仅在检测到环境变量 `FLCLASH_LITE_HOST_SOCK` 时生效，不影响原版独立运行行为）。

## 测试与打包

运行 Swift 宿主单元测试与真实 `FlClashCore` 集成测试：

```bash
cd macos_host && swift test
```

一键构建单包 `dist/FlClashLite.app` 及安装镜像 `dist/FlClashLite-macos-arm64.dmg`（如果本机已安装官方 `/Applications/FlClash.app`，可加 `--prebuilt-core` 跳过重编 Concord Core 与 Go 依赖；加 `--no-dmg` 可仅生成 `.app`）：

```bash
flutter config --enable-macos-arm64-only
./scripts/package_macos_lite.sh --prebuilt-core /Applications/FlClash.app
```

如果已自行完成 `flutter build macos --release`，可直接跳过 Flutter 构建快速合包：

```bash
./scripts/package_macos_lite.sh --skip-flutter-build
```

## 同步上游 `concord-net/FlClash` 代码

本仓库已将 `upstream` 指向 `https://github.com/concord-net/FlClash.git`。后续同步上游更新只需：

```bash
git fetch upstream
git merge upstream/main
# 或希望保持提交线性时使用：git rebase upstream/main
git submodule update --init --recursive
git push origin main
```

由于宿主代码完全位于独立的 `macos_host/` 和 `scripts/package_macos_lite.sh`，对上游 Dart 文件仅触及 10 处极小改动（不修改 `README.md` 与 `pubspec.yaml`），同步上游几乎无冲突。
