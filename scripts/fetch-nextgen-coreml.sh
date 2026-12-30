#!/usr/bin/env bash
# Fetch & convert next-gen Core ML models (SPAN / APISR / MangaJaNai).
# Optional & personal/non-commercial use only (see scripts/README.md for licenses).
# Usage: ./scripts/fetch-nextgen-coreml.sh [span|apisr|mangajanai|all]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:-all}"
CACHE="$ROOT/third_party/.cache/nextgen-coreml"
mkdir -p "$CACHE"

CONVERTER="$ROOT/scripts/convert-nextgen-coreml.py"

usage() {
  echo "Usage: $0 [span|apisr|mangajanai|all]" >&2
  exit 1
}

require_tools() {
  if ! command -v uv >/dev/null 2>&1; then
    echo "缺少 uv，请先安装 uv (https://docs.astral.sh/uv/)" >&2
    exit 1
  fi
  if ! xcrun --find coremlcompiler >/dev/null 2>&1; then
    echo "缺少 xcrun coremlcompiler，请先安装 Xcode Command Line Tools" >&2
    exit 1
  fi
}

download_if_missing() {
  local url="$1"
  local dest="$2"
  if [[ -f "$dest" ]]; then
    echo "cached: $dest"
    return 0
  fi
  echo "downloading: $url"
  local part="${dest}.part"
  rm -f "$part"
  if ! curl -fL --retry 3 --progress-bar -o "$part" "$url"; then
    rm -f "$part"
    echo "download failed: $url" >&2
    exit 1
  fi
  mv "$part" "$dest"
}

compile_mlpackage() {
  local pkg="$1"
  local mlc="$2"
  local stem
  stem="$(basename "$pkg" .mlpackage)"
  local tmp_out
  tmp_out="$(mktemp -d)"
  echo "compiling: $pkg -> $mlc"
  if ! xcrun coremlcompiler compile "$pkg" "$tmp_out"; then
    rm -rf "$tmp_out"
    echo "coremlcompiler failed for: $pkg" >&2
    exit 1
  fi
  if [[ ! -d "$tmp_out/${stem}.mlmodelc" ]]; then
    rm -rf "$tmp_out"
    echo "coremlcompiler missing output: $tmp_out/${stem}.mlmodelc" >&2
    exit 1
  fi
  rm -rf "$mlc"
  mv "$tmp_out/${stem}.mlmodelc" "$mlc"
  rm -rf "$tmp_out"
}

convert_model() {
  local model_key="$1"
  local pth="$2"
  local out_dir="$3"
  local stem="$4"
  mkdir -p "$out_dir"
  local pkg="$out_dir/${stem}.mlpackage"
  local mlc="$out_dir/${stem}.mlmodelc"

  if [[ -d "$pkg" && -d "$mlc" ]]; then
    echo "already ready: $mlc"
    return 0
  fi

  require_tools
  if [[ ! -d "$pkg" ]]; then
    uv run --with "torch==2.7.0" --with coremltools --with spandrel --with pillow --with numpy \
      python3 "$CONVERTER" \
      --model "$model_key" \
      --weights "$pth" \
      --out "$pkg"
  fi
  compile_mlpackage "$pkg" "$mlc"
  echo "done: $mlc"
}

fetch_span() {
  echo "==> [span] 2x_ModernSpanimationV1 (MIT)"
  local out_dir="$ROOT/third_party/span-coreml"
  local pkg="$out_dir/2x_ModernSpanimationV1.mlpackage"
  local mlc="$out_dir/2x_ModernSpanimationV1.mlmodelc"
  if [[ -d "$pkg" && -d "$mlc" ]]; then
    echo "already ready: $mlc"
    return 0
  fi
  local pth="$CACHE/2x_ModernSpanimationV1.pth"
  download_if_missing \
    "https://github.com/TNTwise/Models/releases/download/2x_ModernSpanimationV1/2x_ModernSpanimationV1.pth" \
    "$pth"
  convert_model "span" "$pth" "$out_dir" "2x_ModernSpanimationV1"
}

fetch_apisr() {
  echo "==> [apisr] 2x & 4x APISR RRDB (MIT-NC-1.0, non-commercial)"
  local out_dir="$ROOT/third_party/apisr-coreml"

  local pkg2="$out_dir/2x_APISR_RRDB.mlpackage"
  local mlc2="$out_dir/2x_APISR_RRDB.mlmodelc"
  if [[ -d "$pkg2" && -d "$mlc2" ]]; then
    echo "already ready: $mlc2"
  else
    local pth2="$CACHE/2x_APISR_RRDB_GAN_generator.pth"
    download_if_missing \
      "https://github.com/Kiteretsu77/APISR/releases/download/v0.1.0/2x_APISR_RRDB_GAN_generator.pth" \
      "$pth2"
    convert_model "apisr-2x" "$pth2" "$out_dir" "2x_APISR_RRDB"
  fi

  local pkg4="$out_dir/4x_APISR_RRDB.mlpackage"
  local mlc4="$out_dir/4x_APISR_RRDB.mlmodelc"
  if [[ -d "$pkg4" && -d "$mlc4" ]]; then
    echo "already ready: $mlc4"
  else
    local pth4="$CACHE/4x_APISR_RRDB_GAN_generator.pth"
    download_if_missing \
      "https://github.com/Kiteretsu77/APISR/releases/download/v0.2.0/4x_APISR_RRDB_GAN_generator.pth" \
      "$pth4"
    convert_model "apisr-4x" "$pth4" "$out_dir" "4x_APISR_RRDB"
  fi
}

fetch_mangajanai() {
  echo "==> [mangajanai] 2x_IllustrationJaNai_V3detail_SPAN_S_40k (CC-BY-NC-4.0, non-commercial)"
  local out_dir="$ROOT/third_party/mangajanai-coreml"
  local pkg="$out_dir/2x_IllustrationJaNai_V3detail_SPAN_S.mlpackage"
  local mlc="$out_dir/2x_IllustrationJaNai_V3detail_SPAN_S.mlmodelc"
  if [[ -d "$pkg" && -d "$mlc" ]]; then
    echo "already ready: $mlc"
    return 0
  fi

  local w_name="2x_IllustrationJaNai_V3detail_SPAN_S_40k_fp16.safetensors"
  local weights="$CACHE/$w_name"
  if [[ ! -f "$weights" ]]; then
    local zip="$CACHE/IllustrationJaNai_V3detail.zip"
    download_if_missing \
      "https://github.com/the-database/MangaJaNai/releases/download/3.0.0/IllustrationJaNai_V3detail.zip" \
      "$zip"
    echo "extracting only $w_name from zip..."
    if ! unzip -j -o "$zip" "*${w_name}" -d "$CACHE"; then
      rm -f "$zip"
      echo "error: failed to unzip $w_name from $zip" >&2
      exit 1
    fi
    rm -f "$zip"
    if [[ ! -f "$weights" ]]; then
      echo "error: failed to extract $w_name" >&2
      exit 1
    fi
  fi
  convert_model "mangajanai" "$weights" "$out_dir" "2x_IllustrationJaNai_V3detail_SPAN_S"
}

case "$TARGET" in
  span) fetch_span ;;
  apisr) fetch_apisr ;;
  mangajanai) fetch_mangajanai ;;
  all)
    fetch_span
    fetch_apisr
    fetch_mangajanai
    ;;
  *)
    usage
    ;;
esac

echo "==> nextgen Core ML fetch complete ($TARGET)"
