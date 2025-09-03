#!/usr/bin/env bash
set -euo pipefail

# 用法：
#   ./fetchpairs.sh /path/to/root_dir
# 例如：
#   ./fetchpairs.sh ./v1516

ROOT="${1:-.}"

# Linux 主仓（git.kernel.org）
BASE_URL="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"

# 下载 URL -> 文件（创建父目录，失败时报错；带简单重试）
fetch() {
  local url="$1" out="$2"
  mkdir -p "$(dirname "$out")"
  curl -fsSL -m 60 --retry 3 --retry-delay 1 "$url" -o "$out"
}

# 从补丁内容中解析“After 路径”（b/<path>）
extract_after_paths() {
  # 从 stdin 读 .patch，输出去重后的路径列表
  sed -n 's|^diff --git a/\(.*\) b/\(.*\)$|\2|p' | sort -u
}

# 解析某个目录里的 fileDownload.txt，输出 "version<TAB>commit"（去重）
parse_pairs_from_file() {
  local file="$1"
  local version=""
  local line ver sha
  local tmp="$(mktemp)"; : > "$tmp"

  # 逐行读取（去掉 CR；兼容 "version: v6.15-rc1" 和 "version:v6.15-rc1"）
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"

    case "$line" in
      [Vv][Ee][Rr][Ss][Ii][Oo][Nn]*:*)
        ver="$(printf %s "$line" | grep -Eo 'v[0-9]+(\.[0-9]+)*(-rc[0-9]+)?' || true)"
        if [ -n "$ver" ]; then version="$ver"; fi
        ;;
      [Cc][Oo][Mm][Mm][Ii][Tt]*:*)
        sha="$(printf %s "$line" | grep -Eo '[0-9a-fA-F]{7,40}' || true)"
        if [ -n "$version" ] && [ -n "$sha" ]; then
          printf '%s\t%s\n' "$version" "$sha" >> "$tmp"
        fi
        ;;
      *) : ;;
    esac
  done < "$file"

  sort -u "$tmp"
  rm -f "$tmp"
}

# -------------------- 主流程 --------------------
if [ ! -d "$ROOT" ]; then
  echo "ERROR: 根目录不存在：$ROOT" >&2
  exit 1
fi

# 遍历 ROOT 下一级子目录
find "$ROOT" -mindepth 1 -maxdepth 1 -type d | sort | while IFS= read -r DIR; do
  LIST="$DIR/fileDownload.txt"
  if [ ! -f "$LIST" ]; then
    echo "跳过：$DIR（无 fileDownload.txt）"
    continue
  fi

  echo "== 处理目录：$DIR =="

  pairs="$(parse_pairs_from_file "$LIST")"
  if [ -z "$pairs" ]; then
    echo "  未解析到任何 (version, commit) 配对，跳过。"
    continue
  fi

  DIFF_DIR="$DIR/diff"
  AFTER_DIR="$DIR/After"
  BEFORE_DIR="$DIR/before"
  mkdir -p "$DIFF_DIR" "$AFTER_DIR" "$BEFORE_DIR"

  # 逐对处理
  printf '%s\n' "$pairs" | while IFS=$'\t' read -r VERSION COMMIT; do
    [ -z "$VERSION" ] && continue
    [ -z "$COMMIT" ] && continue
    echo "  -> version=$VERSION , commit=$COMMIT"

    # 1) 下载补丁
    PATCH_FILE="$DIFF_DIR/${COMMIT}.patch"
    if [ ! -s "$PATCH_FILE" ]; then
      PATCH_URL="$BASE_URL/patch/?id=${COMMIT}"
      if ! fetch "$PATCH_URL" "$PATCH_FILE"; then
        ALT_URL="https://git.kernel.org/linus/${COMMIT}.patch"
        echo "     主 URL 失败，改用备用：$ALT_URL"
        fetch "$ALT_URL" "$PATCH_FILE"
      fi
    else
      echo "     已存在 patch：$PATCH_FILE"
    fi

    # 2) 解析补丁改动的 After 文件路径
    tmpfiles="$(mktemp)"
    extract_after_paths < "$PATCH_FILE" > "$tmpfiles"

    if [ ! -s "$tmpfiles" ]; then
      echo "     * 补丁中未解析到改动文件，跳过。"
      rm -f "$tmpfiles"
      continue
    fi

    # 3) 下载 After（该 commit 对应的文件内容）
    while IFS= read -r f || [ -n "$f" ]; do
      [ -z "$f" ] && continue
      OUT="$AFTER_DIR/${COMMIT}/${f}"
      echo "     After: $f"
      URL="$BASE_URL/plain/${f}?id=${COMMIT}"
      if ! fetch "$URL" "$OUT"; then
        echo "NOTE: 无法获取 ${COMMIT}:${f}（可能该文件在此提交被删除或不可读）。" > "${OUT}.SKIPPED"
      fi
    done < "$tmpfiles"

    # 4) 下载 before（该 version 下的文件内容）
    while IFS= read -r f || [ -n "$f" ]; do
      [ -z "$f" ] && continue
      OUT="$BEFORE_DIR/${VERSION}/${COMMIT}/${f}"
      echo "     before(${VERSION}): $f"
      URL="$BASE_URL/plain/${f}?id=${VERSION}"
      if ! fetch "$URL" "$OUT"; then
        echo "NOTE: ${f} 在 ${VERSION} 不存在（路径变更或尚未引入）。" > "${OUT}.MISSING"
      fi
    done < "$tmpfiles"

    rm -f "$tmpfiles"
  done
done

echo ">>> 完成。每个子目录已生成：diff/、After/、before/。"
