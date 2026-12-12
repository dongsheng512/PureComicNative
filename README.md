# PureComic

[![CI](https://github.com/dongsheng512/PureComicNative/actions/workflows/ci.yml/badge.svg)](https://github.com/dongsheng512/PureComicNative/actions/workflows/ci.yml)
[![version](https://img.shields.io/badge/version-v1.0.0-6bb6ff)](https://github.com/dongsheng512/PureComicNative/tags)

本地优先的 Apple Silicon macOS 原生 **漫画增强 + 阅读 + 书库** 应用。

Local-first native macOS (Apple Silicon) **comic enhancer, reader, and library**.

技术栈：**SwiftUI + AppKit (macOS 14+, Liquid Glass) + Rust `purecomic-daemon` + Core ML**

当前版本：**v1.0.0**。引擎拉取与打包说明见 [scripts/README.md](scripts/README.md)。

## 能做什么

- **书库**：导入 Folder / ZIP / CBZ / CBR / CB7 / EPUB / MOBI / AZW3 / PDF，封面缓存、合集、排序、多选批量增强
- **阅读器**：单页 / 双页 / 竖读（条漫）、LTR / RTL、缩放平移、智能适应窗口、原版 / 实体书 / 画册显示方案、Metal 即时预增强与 Core ML 实时超分
- **AI 画质（macOS Core ML，Golden 3）**
  - **Real-CUGAN Core ML**：2×，默认保守（护网点），可调去噪；阅读器与整本导出共用
  - **Real-ESRGAN Anime 4×**：4× 动漫超分
  - **AnimeVideo v3 Core ML**：4× 极速动漫超分（ANE 友好）
  - 整本增强：同一套 Core ML 引擎导出 CBZ / ZIP / Folder

## 仓库结构

```text
PureComic/
├── apps/macos/            # SwiftUI + AppKit 原生客户端（PureComic, Reader, Library, Enhance, DaemonClient, DesignSystem）
├── crates/
│   ├── comic-core/        # 导入导出、归档安全、任务状态机、书库与阅读缓存
│   ├── comic-engines/     # Core ML（Real-CUGAN、Real-ESRGAN、AnimeVideo）+ mock
│   └── comic-daemon/      # 独立守护进程（stdin/stdout NDJSON RPC + mimalloc）
├── third_party/           # Core ML pin / NOTICE
└── scripts/               # fetch / dev / release 打包脚本
```

## 前置条件

- Apple Silicon Mac，macOS 14+（Liquid Glass 视觉特性需 macOS 26+，旧系统自动降级）
- Xcode / Swift 6.0+
- Rust stable（`rustup`）
- Core ML 模型：运行下方 fetch 脚本下载到 `third_party/`

## 开发与测试

```bash
# 拉取 Golden 3 Core ML 模型
./scripts/fetch-realcugan-coreml.sh
./scripts/fetch-realesrgan-coreml.sh
./scripts/fetch-animevideo-coreml.sh

# 运行 Rust 测试
cargo test --workspace

# 运行 Swift 测试（含 daemon 进程通信测试）
cargo build -p comic-daemon
PURECOMIC_DAEMON_BIN="$PWD/target/debug/purecomic-daemon" swift test --package-path apps/macos

# 构建并启动开发版 PureComic Dev.app
./scripts/dev-native.sh
```

找不到 Core ML 模型时，开发配置可回退 mock；**发行包默认不回退**。强制 mock：`COMIC_USE_MOCK=1`。

模型体积较大，**不入库**。Pin 与说明：`third_party/*.pin.json`、`third_party/NOTICE`、[scripts/README.md](scripts/README.md)。

## macOS 打包

```bash
./scripts/package-macos-native.sh
```

产物输出至 `dist-native/PureComic-<version>-macos-arm64.dmg`（不入库）。

## 许可

应用代码 **Apache-2.0**（见 [LICENSE](LICENSE)）。  
第三方引擎/模型见 [`third_party/NOTICE`](third_party/NOTICE)。
