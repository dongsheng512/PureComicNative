# Scripts

模型文件**不提交到 Git**，由下列脚本下载或转换到 `third_party/`。

## Core ML 模型拉取（Golden 3）

### `fetch-realcugan-coreml.sh`

从官方 Real-CUGAN `updated_weights.zip` 把 SE 2× 转成 Core ML `.mlpackage`（保守 / denoise1–3），写入 `third_party/realcugan-coreml/`。阅读器与整本导出的默认引擎。需要本机 `torch` + `coremltools`。

```bash
pip3 install torch coremltools
./scripts/fetch-realcugan-coreml.sh
```

Pin：`third_party/realcugan-coreml.pin.json`。`.mlpackage` / `.mlmodelc` 不入库。

### `fetch-realesrgan-coreml.sh`

下载 **Real-ESRGAN Anime 4×** Core ML（`RealESRGAN_x4plus_anime_6B`）到 `third_party/realesrgan-coreml/`。

```bash
./scripts/fetch-realesrgan-coreml.sh
```

Pin：`third_party/realesrgan-coreml.pin.json`（下载后强制 sha256 校验）。`.mlmodel` / `.mlmodelc` 不入库。

### `fetch-animevideo-coreml.sh`

下载 **realesr-animevideov3**（Compact/SRVGGNet）权重并转换为 Core ML fp16 mlprogram，写入 `third_party/animevideo-coreml/`（4× 极速引擎，ANE 友好）。需要 `uv`。

```bash
./scripts/fetch-animevideo-coreml.sh
```

Pin：`third_party/animevideo-coreml.pin.json`。`.mlpackage` / `.mlmodelc` 不入库。

## 新一代 Core ML 模型拉取（可选，按需下载）

### `fetch-nextgen-coreml.sh`

下载 PyTorch 权重并通过 `scripts/convert-nextgen-coreml.py`（`spandrel` + `coremltools`，固定 `512×512` FP16 I/O `mlprogram`、`macOS14+`）转换与预编译 `.mlmodelc`，包含 `256×256` replicate-pad FP16 vs FP32 内部区域 PSNR 校验。需要 `uv` 与 Xcode Command Line Tools（`xcrun coremlcompiler`）。

```bash
# 下载并转换全部 3 个新模型
./scripts/fetch-nextgen-coreml.sh

# 按需单个下载
./scripts/fetch-nextgen-coreml.sh span
./scripts/fetch-nextgen-coreml.sh apisr
./scripts/fetch-nextgen-coreml.sh mangajanai
```

| 参数 | 输出目录 | 定位与特点 | 上游许可 |
| --- | --- | --- | --- |
| `span` | `third_party/span-coreml/2x_ModernSpanimationV1.{mlpackage,mlmodelc}` | **SPAN 2×** 极速原味，黑白与彩漫无暗偏，轻量 ANE 友好 | `MIT` |
| `apisr` | `third_party/apisr-coreml/{2x,4x}_APISR_RRDB.{mlpackage,mlmodelc}` | **APISR 2×/4×** 彩漫精修，线条锐利无油画感（来自 `v0.1.0` / `v0.2.0`） | `MIT-NC-1.0` |
| `mangajanai` | `third_party/mangajanai-coreml/2x_IllustrationJaNai_V3detail_SPAN_S.{mlpackage,mlmodelc}` | **MangaJaNai 2×**（V3detail SPAN_S，0.83 MB）保留细腻网点 + 黑墨白纸优化 + 彩页原生支持 | `CC-BY-NC-4.0` |

> **许可提醒**：上述模型权重仅用于**个人学习与非商用场景**，请按需本地下载转换，切勿随仓库或商用产物再分发（尤其是 `APISR` 的 `MIT-NC-1.0` 与 `MangaJaNai` 的 `CC-BY-NC-4.0`）。权重缓存位于 `third_party/.cache/nextgen-coreml/`。
>
> **正式打包阵容（Golden 3）**：`package-macos-native.sh` 默认校验并仅打包 `.mlmodelc`（回退 `.mlpackage`）：`apisr-coreml`（2×/4×）、`mangajanai-coreml`（2× V3detail SPAN_S）、`span-coreml`（2× ModernSpanimationV1）。

## 开发与打包

```bash
# 构建并启动开发版（PureComic Dev.app，数据目录 app.comic.enhance.dev）
./scripts/dev-native.sh

# 仅构建不启动
./scripts/dev-native.sh --build-only

# 构建 Release PureComic.app 并生成 DMG（输出到 dist-native/）
./scripts/package-macos-native.sh
```

找不到 Core ML 模型时开发版可回退 mock；强制 mock：`COMIC_USE_MOCK=1`。
