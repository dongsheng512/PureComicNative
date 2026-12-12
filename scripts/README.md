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
