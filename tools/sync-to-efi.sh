#!/bin/bash
#
# sync-to-efi.sh -- 把仓库中的 EFI 单向同步到实际引导分区
#
#   仓库 : <本脚本所在仓库>/EFI   （git 存档副本，路径按脚本位置自动推导）
#   分区 : /Volumes/EFI/EFI        （真正在用的那份）
#
# ===== 核心安全规则（勿删改）=====
#   分区上的三码 SystemSerialNumber / MLB / SystemUUID / ROM 是独立生成、
#   正在使用的机器身份，与仓库中的那套不同（见 .workbuddy/memory/MEMORY.md）。
#   同步 config.plist 时本脚本**强制保留分区上的这四个值**，绝不用仓库的覆盖，
#   否则 iMessage / Find My 等依赖机器身份的绑定会立即失效。
#
# 用法:
#   tools/sync-to-efi.sh diff      仅列出两侧差异，不改动任何文件
#   tools/sync-to-efi.sh config    只同步 OC/config.plist（三码受保护）
#   tools/sync-to-efi.sh kexts     只同步 OC/Kexts
#   tools/sync-to-efi.sh acpi      只同步 OC/ACPI
#   tools/sync-to-efi.sh drivers   只同步 OC/Drivers
#   tools/sync-to-efi.sh tools     只同步 OC/Tools
#   tools/sync-to-efi.sh all       同步 BOOT + OC 下全部子目录 + OC 直属文件
#                                  （OpenCore.efi 等）+ config.plist
#
# 可选参数:
#   -n, --dry-run   只预览将要做的改动，不写入任何内容
#   -y, --yes       跳过交互确认
#   -h, --help      显示帮助
#
# 每次真正写入前会把分区完整备份到 ~/efi-backups/<时间戳>-presync/，
# 脚本结束时会打印回滚命令。
#
set -uo pipefail

# 仓库根目录按脚本自身位置推导（本脚本位于 <仓库>/tools/ 下），
# 这样换机器 / 换用户名都能直接用，也不必把个人路径写死在仓库里。
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_EFI="$REPO_ROOT/EFI"
TARGET_EFI="/Volumes/EFI/EFI"
BACKUP_ROOT="$HOME/efi-backups"

# 受保护字段：key|type（type 为 string 或 data）
PROTECTED=(
  "PlatformInfo.Generic.SystemSerialNumber|string"
  "PlatformInfo.Generic.MLB|string"
  "PlatformInfo.Generic.SystemUUID|string"
  "PlatformInfo.Generic.ROM|data"
)

# 精简清单: 只留在仓库、不推送到分区的路径（见 tools/esp-lite.txt）
LITE_FILE="$REPO_ROOT/tools/esp-lite.txt"
LITE_EXACTS=()
LITE_PREFIXES=()

DRY_RUN=0
ASSUME_YES=0
MODE=""
WORK=""
BK=""
RC=0

# ---------------------------------------------------------------- 基础工具

die() { printf '\n\033[31m错误\033[0m: %s\n' "$*" >&2; exit 1; }
warn() { printf '\033[33m  注意\033[0m: %s\n' "$*"; }
step() { printf '\n\033[1m%s\033[0m\n' "$*"; }

usage() {
  awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"
}

# 脱敏显示敏感值
mask() {
  local v="$1"
  local n="${#v}"
  if [ "$n" -gt 8 ]; then
    printf '%s…%s' "${v:0:4}" "${v: -4}"
  else
    printf '%s' "$v" | sed 's/./*/g'
  fi
}

count_files() {
  find "$1" -type f ! -name '._*' ! -name '.DS_Store' 2>/dev/null | wc -l | tr -d ' '
}

read_key() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }

# ---------------------------------------------------------------- 精简清单
#
# tools/esp-lite.txt 列出「仓库留档、分区不放」的路径（readme、备用 config、
# 无对应硬件的 kext 等）。三件事都依赖它:
#   - sync_dir / do_diff / finish 不把这些路径当成差异或缺失
#   - 推送后按清单剪枝，保证跑一次 sync 不会让分区重新变胖
#
# 注意 bash 3.2 的行为: 空数组展开 "$arr[@]" 在 set -u 下会报 unbound variable，
# 所以下面统一用 ${arr[@]+"${arr[@]}"} 这种保护写法，勿简化。

load_lite() {
  LITE_EXACTS=()
  LITE_PREFIXES=()
  [ -f "$LITE_FILE" ] || return 0
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -z "$line" ] && continue
    case "$line" in
      *'*') LITE_PREFIXES[${#LITE_PREFIXES[@]}]="${line%\*}" ;;
      *)    LITE_EXACTS[${#LITE_EXACTS[@]}]="$line" ;;
    esac
  done < "$LITE_FILE"
}

# $1 = 相对 EFI/ 的路径
is_lite() {
  local p="$1" x
  for x in ${LITE_EXACTS[@]+"${LITE_EXACTS[@]}"}; do
    [ "$p" = "$x" ] && return 0
  done
  for x in ${LITE_PREFIXES[@]+"${LITE_PREFIXES[@]}"}; do
    case "$p" in "$x"*) return 0 ;; esac
  done
  return 1
}

# $1 = 仓库侧目录, $2 = 相对 EFI/ 的前缀；输出该目录下命中清单的文件数
count_lite() {
  local root="$1" rel="$2" f n=0
  while IFS= read -r f; do
    is_lite "$rel/$f" && n=$((n + 1))
  done < <(cd "$root" && find . -type f ! -name '._*' ! -name '.DS_Store' | sed 's|^\./||' 2>/dev/null)
  printf '%s' "$n"
}

# 按清单剪掉目标侧已推送过去的留档项
# $1 = 目标侧目录, $2 = 相对 EFI/ 的前缀
prune_lite() {
  local dst="$1" rel="$2" x sub
  for x in ${LITE_EXACTS[@]+"${LITE_EXACTS[@]}"}; do
    case "$x" in
      "$rel"/*) sub="${x#"$rel"/}"; [ -f "$dst/$sub" ] && rm -f "$dst/$sub" ;;
    esac
  done
  for x in ${LITE_PREFIXES[@]+"${LITE_PREFIXES[@]}"}; do
    case "$x" in
      "$rel"/*)
        sub="${x#"$rel"/}"; sub="${sub%/}"
        [ -n "$sub" ] && [ -d "$dst/$sub" ] && rm -rf "$dst/$sub"
        ;;
    esac
  done
  return 0
}

# 生成 diff -x 参数（按 basename 排除），供 do_diff / finish 复用
EXCL_ARGS=()
build_excl() {
  EXCL_ARGS=()
  local x b
  for x in ${LITE_EXACTS[@]+"${LITE_EXACTS[@]}"} ${LITE_PREFIXES[@]+"${LITE_PREFIXES[@]}"}; do
    b="${x%/}"; b="${b##*/}"
    [ -n "$b" ] || continue
    # 目录型前缀（以 / 结尾）用 dir 名排除；名字型前缀（config.plist.bak.）补 * 当通配
    case "$x" in *'/') ;; *) b="${b}*" ;; esac
    EXCL_ARGS[${#EXCL_ARGS[@]}]="-x"
    EXCL_ARGS[${#EXCL_ARGS[@]}]="$b"
  done
}

# ---------------------------------------------------------------- 前置检查

preflight() {
  [ -d "$REPO_EFI/OC" ] || die "仓库 EFI 目录不存在: $REPO_EFI"
  [ -d "$TARGET_EFI/OC" ] || die "EFI 分区未挂载或路径不对: $TARGET_EFI"
  # 目标必须位于 /Volumes 下的一个真实挂载卷内（ESP 通常挂在 /Volumes/EFI）
  local mnt
  mnt="$(df -P "$TARGET_EFI" 2>/dev/null | awk 'NR==2{print $NF}')"
  case "$mnt" in
    /Volumes/*) ;;
    *) die "$TARGET_EFI 不在 /Volumes 下的挂载卷中（当前挂载点为 ${mnt:-未知}），请先挂载 EFI 分区" ;;
  esac
  command -v plutil >/dev/null 2>&1 || die "找不到 plutil（本脚本依赖 macOS 自带的 /usr/bin/plutil）"
}

# ---------------------------------------------------------------- 差异预览

do_diff() {
  step "两侧差异（已排除 ._* 与 .DS_Store）"
  local out
  out="$(diff -r -q -x '._*' -x '.DS_Store' \
           ${EXCL_ARGS[@]+"${EXCL_ARGS[@]}"} "$REPO_EFI" "$TARGET_EFI" 2>&1)"
  if [ -z "$out" ]; then
    echo "  两侧完全一致 ✓"
    return 0
  fi
  printf '%s\n' "$out" | while IFS= read -r line; do
    case "$line" in
      "Only in $TARGET_EFI"*) printf '  \033[33m[仅分区有]\033[0m %s\n' "${line#Only in }" ;;
      "Only in $REPO_EFI"*)   printf '  \033[36m[仅仓库有]\033[0m %s\n' "${line#Only in }" ;;
      "Files "*)              printf '  \033[31m[内容不同]\033[0m %s\n' "$line" ;;
      *)                      printf '  %s\n' "$line" ;;
    esac
  done
  echo
  echo "  （[仅分区有] 的 APPLE/UPDATERS/* 是 macOS 自己写入的固件更新器，属正常）"
  echo "  （已按 tools/esp-lite.txt 忽略 $((${#LITE_EXACTS[@]} + ${#LITE_PREFIXES[@]})) 条「仅仓库留档」路径）"
}

# ---------------------------------------------------------------- 备份

make_backup() {
  local ts; ts="$(date +%Y%m%d-%H%M%S)"
  BK="$BACKUP_ROOT/$ts-presync"
  step "备份 EFI 分区"
  mkdir -p "$BK" || die "无法创建备份目录: $BK"
  cp -R "$TARGET_EFI" "$BK/EFI-partition" || die "备份失败，已中止（分区未做任何改动）"
  sync

  # 复验：逐文件比对（排除 macOS 元数据）。
  # ⚠ 这里不能用「文件计数」比对：cp 从 FAT 卷往外拷时会把 ._* 当作资源派生
  #   元数据吸附到对应文件上，不落成独立文件，计数必然比源少（实测 216 vs 125），
  #   但内容其实是完整的。计数会误报，逐文件比对才是可靠判据。
  local d
  d="$(diff -r -q -x '._*' -x '.DS_Store' "$TARGET_EFI" "$BK/EFI-partition" 2>&1)"
  if [ -n "$d" ]; then
    printf '%s\n' "$d"
    die "备份复验失败（上方为差异明细），已中止（分区未做任何改动）"
  fi
  echo "  $BK/EFI-partition  （$(count_files "$BK/EFI-partition") 个文件，逐文件复验通过）"
}

# ---------------------------------------------------------------- 同步 config.plist

# 把行首缩进统一成仓库风格：4 空格、顶层 <dict> 从 1 级开始。
# 起因：plutil -replace（注入三码）和 plistlib.dump（剔除精简条目）都会整份
# 重写文件，而这两者只能用 Tab 缩进 —— plistlib 的 XML writer 里缩进是硬编码
# 的 '\t'，没有参数可调。此外 plutil 输出的顶层 <dict> 是 0 级，比仓库浅一层。
# 两者叠加的结果：语义完全等价，但文本 diff 报几千行，把真实改动埋掉。
normalize_indent() {
  python3 - "$1" <<'PY'
import sys, re
p = sys.argv[1]
lines = open(p, encoding='utf-8').read().split('\n')

def ind(l):
    return len(l) - len(l.lstrip(' '))

# 1) Tab 展开成 4 空格（plistlib 每级一个 \t）
steps = []
if any('\t' in l for l in lines):
    lines = [re.sub(r'^\t+', lambda m: '    ' * len(m.group(0)), l) for l in lines]
    steps.append('Tab -> 4 空格')

# 2) plutil 的顶层 <dict> 是 0 级，整体右移一层，与仓库对齐
top = next((ind(l) for l in lines if l.strip() == '<dict>'), None)
if top == 0:
    out = []
    for l in lines:
        s = l.strip()
        if (not s or s.startswith('<?xml') or s.startswith('<!DOCTYPE')
                or s.startswith('<plist') or s == '</plist>'):
            out.append(l)
        else:
            out.append('    ' + l)
    lines = out
    steps.append('顶层 dict 对齐到 1 级')

# 3) 短的 <data> 被 plutil 拆成三行，仓库是单行，合并回去（含空 data）
s = '\n'.join(lines)
merged = re.sub(r'<data>\n[ \t]*([^\n]*?)\n[ \t]*</data>', r'<data>\1</data>', s)
merged = re.sub(r'<data>\n[ \t]*</data>', '<data></data>', merged)
if merged != s:
    lines = merged.split('\n')
    steps.append('短 <data> 合并为单行')

if steps:
    open(p, 'w', encoding='utf-8').write('\n'.join(lines))
    print("    缩进: %s（统一为仓库风格）" % '，'.join(steps))
PY
}

# 精简清单内的 kext 文件不推送，所以分区 config 里对应的条目也不能留 ——
# 留着就是悬空引用，OpenCore 会为它打 warning（DEBUG 日志里很容易被误读成故障）。
# 只剔 Enabled=false 的；若有人把清单内的 kext 启用了，保留条目但大声告警。
prune_config_lite() {
  local cfg="$1" lite_pre="" x
  for x in ${LITE_PREFIXES[@]+"${LITE_PREFIXES[@]}"}; do lite_pre="${lite_pre}${x}|"; done
  [ -n "$lite_pre" ] || return 0
  python3 - "$cfg" "$lite_pre" <<'PY'
import sys, plistlib
cfg, lite = sys.argv[1], sys.argv[2]
pre = [x for x in lite.split('|') if x]
d = plistlib.load(open(cfg, 'rb'))
add = d.get('Kernel', {}).get('Add')
if not isinstance(add, list) or not pre:
    sys.exit(0)
kept, warn = [], []
for e in add:
    rel = 'OC/Kexts/' + str(e.get('BundlePath', '')) + '/'
    if any(rel.startswith(p) for p in pre):
        if not e.get('Enabled'):
            continue
        warn.append(e.get('BundlePath', ''))
    kept.append(e)
if len(kept) != len(add):
    d['Kernel']['Add'] = kept
    plistlib.dump(d, open(cfg, 'wb'), fmt=plistlib.FMT_XML, sort_keys=False)
    print("    Kernel.Add: %d -> %d 条（剔除精简清单内的 %d 条禁用项）"
          % (len(add), len(kept), len(add) - len(kept)))
for w in warn:
    print("    警告: %s 在精简清单内却被启用 —— 它的文件不会推送到分区，请二选一" % w)
PY
}

sync_config() {
  local src="$REPO_EFI/OC/config.plist"
  local dst="$TARGET_EFI/OC/config.plist"

  step "同步 OC/config.plist（三码受保护）"
  [ -f "$src" ] || die "源不存在: $src"
  [ -f "$dst" ] || die "目标不存在: ${dst}（首次部署请手工处理，本脚本只做增量同步）"

  local tmp="$WORK/config.plist.synced"
  cp "$src" "$tmp" || die "复制到临时文件失败"

  echo "  以下字段将保留分区侧的值（不会被仓库覆盖）:"
  local spec key type val flag
  for spec in "${PROTECTED[@]}"; do
    key="${spec%%|*}"; type="${spec##*|}"
    val="$(read_key "$dst" "$key")"
    [ -n "$val" ] || die "分区 $key 读取为空，拒绝同步（避免写入空值）"
    if [ "$type" = "data" ]; then flag="-data"; else flag="-string"; fi
    plutil -replace "$key" "$flag" "$val" "$tmp" >/dev/null \
      || die "写入 $key 失败"
    printf '    %-20s %s\n' "${key##*.}" "$(mask "$val")"
  done

  plutil -lint "$tmp" >/dev/null 2>&1 || die "生成的 config.plist 语法无效，已中止"

  # 复核：写入后必须与分区值逐一相等
  for spec in "${PROTECTED[@]}"; do
    key="${spec%%|*}"
    [ "$(read_key "$tmp" "$key")" = "$(read_key "$dst" "$key")" ] \
      || die "复核失败: $key 未被正确保留"
  done
  echo "  复核: 四个字段已确认等于分区值 ✓"

  prune_config_lite "$tmp"
  normalize_indent "$tmp"

  # 展示除三码外还有哪些差异会被带过去
  local extra
  extra="$(diff <(plutil -convert xml1 -o - "$dst") \
                <(plutil -convert xml1 -o - "$tmp") 2>/dev/null | grep -c '^[<>]')"
  echo "  另有 $extra 行内容差异将按仓库版本写入"

  if [ "$DRY_RUN" = 1 ]; then
    echo "  [dry-run] 未写入。"
    return 0
  fi

  cp "$tmp" "$dst" || die "写入目标 config.plist 失败"
  sync
  echo "  已写入 $dst"
  if grep -q "$(printf '\t')" "$dst" 2>/dev/null; then
    echo "  警告: 写入后仍存在 Tab 缩进，请检查 normalize_indent"
  fi
}

# ---------------------------------------------------------------- 同步目录

sync_dir() {
  local rel="$1"
  local src="$REPO_EFI/$rel"
  local dst="$TARGET_EFI/$rel"

  step "同步 $rel"
  [ -d "$src" ] || die "源目录不存在: $src"

  case "$dst" in
    "$TARGET_EFI"/*) ;;
    *) die "拒绝操作不安全的路径: $dst" ;;
  esac

  local n; n="$(count_files "$src")"
  [ "$n" -gt 0 ] || die "源目录内没有任何文件，拒绝同步: $rel"

  local lite_n; lite_n="$(count_lite "$src" "$rel")"

  if [ "$DRY_RUN" = 1 ]; then
    local cur; cur=$([ -d "$dst" ] && count_files "$dst" || echo 0)
    if [ "$lite_n" -gt 0 ]; then
      echo "  [dry-run] 将用仓库的 $((n - lite_n)) 个文件替换分区现有的 $cur 个（另有 $lite_n 个按 esp-lite.txt 留档不推）"
    else
      echo "  [dry-run] 将用仓库的 $n 个文件替换分区现有的 $cur 个"
    fi
    return 0
  fi

  [ -d "$dst" ] && rm -rf "$dst"
  mkdir -p "$dst" || die "创建目标目录失败: $dst"
  cp -R "$src"/. "$dst"/ || die "复制失败: $rel"
  prune_lite "$dst" "$rel"
  sync

  local m want; m="$(count_files "$dst")"; want=$((n - lite_n))
  if [ "$m" = "$want" ]; then
    if [ "$lite_n" -gt 0 ]; then
      printf '  %d 个文件已同步 ✓（按 esp-lite.txt 跳过 %d 个仓库留档项）\n' "$m" "$lite_n"
    else
      printf '  %d 个文件已同步 ✓\n' "$m"
    fi
  else
    printf '  文件数不一致: 预期 %d（源 %d − 留档 %d） / 目标 %d ✗\n' "$want" "$n" "$lite_n" "$m"
    RC=1
  fi
}

# ---------------------------------------------------------------- OC 直属文件
#
# ⚠ 这里曾经漏过一次，务必保留：
#   OC/OpenCore.efi 是直接放在 OC/ 目录下的**文件**，不属于任何子目录，
#   而上面的 sync_dir 只处理「目录」。若只同步子目录，就会出现
#   「1.0.8 的驱动/OpenRuntime + 1.0.7 的 OpenCore.efi」这种最危险的不匹配
#   （OpenRuntime 与 OpenCore 是版本锁定的，不匹配会导致引导失败）。
#   所以 OC/ 下的直属文件必须单独同步。
#
#   config*.plist 不在这里处理：config.plist 由 sync_config 负责（三码受保护），
#   另外几份备用 config 属上游存档，列在 tools/esp-lite.txt 里，不参与自动同步。

sync_oc_root_files() {
  step "同步 OC/ 下的直属文件（OpenCore.efi 等）"
  local f name n=0
  for f in "$REPO_EFI"/OC/* "$REPO_EFI"/OC/.content*; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"
    case "$name" in
      config*.plist) continue ;;
    esac
    # 精简清单里的文件（如 readme.md）只留仓库，不推送
    is_lite "OC/$name" && continue

    if [ "$DRY_RUN" = 1 ]; then
      if cmp -s "$f" "$TARGET_EFI/OC/$name" 2>/dev/null; then
        echo "  [dry-run] $name  已一致"
      else
        echo "  [dry-run] $name  将写入（源 $(stat -f '%z' "$f") 字节）"
        n=$((n + 1))
      fi
      continue
    fi

    cmp -s "$f" "$TARGET_EFI/OC/$name" 2>/dev/null && continue
    cp "$f" "$TARGET_EFI/OC/$name" || die "复制失败: OC/$name"
    printf '  %s  (%s 字节)\n' "$name" "$(stat -f '%z' "$f")"
    n=$((n + 1))
  done
  [ "$DRY_RUN" = 1 ] || sync
  printf '  %d 个直属文件已更新\n' "$n"
}

# ---------------------------------------------------------------- 收尾

# 清理写入过程中带上来的 macOS 元数据。
# 注意两点：
#   1. AppleDouble 文件存放在**父目录**（如 OC/._Kexts 是 Kexts 目录的元数据），
#      删除子目录时不会连带删掉，所以必须全盘扫一遍；
#   2. APPLE/ 是 macOS 自己写入的固件更新器目录，不属于我们管，保持不动。
clean_metadata() {
  find "$TARGET_EFI" -name '._*' -not -path "*/APPLE/*" -delete >/dev/null 2>&1
  find "$TARGET_EFI" -name '.DS_Store' -not -path "*/APPLE/*" -delete >/dev/null 2>&1
  return 0
}

# 根级 / OC 级的精确路径留档项（readme.md、config.plist.bak.* 等）如果之前被
# 手工放到分区上了，`all` 模式里顺手清掉 —— 否则它们会一直躺在 ESP 上占地方，
# 又因为清单豁免而不被 diff 报出来。
prune_lite_exacts() {
  local x n=0 d b f
  for x in ${LITE_EXACTS[@]+"${LITE_EXACTS[@]}"}; do
    if [ -f "$TARGET_EFI/$x" ]; then
      rm -f "$TARGET_EFI/$x" && printf '  清理留档项: %s\n' "$x" && n=$((n + 1))
    fi
  done
  # 名字型前缀（config.plist.bak. 之类）：在父目录里按前缀删除。
  # 目录型前缀（以 / 结尾）交给 sync_dir 里的 prune_lite 处理，这里跳过。
  for x in ${LITE_PREFIXES[@]+"${LITE_PREFIXES[@]}"}; do
    case "$x" in *'/') continue ;; esac
    d="${x%/*}"; b="${x##*/}"
    for f in "$TARGET_EFI/$d/$b"*; do
      [ -f "$f" ] || continue
      rm -f "$f" && printf '  清理留档项: %s/%s\n' "$d" "${f##*/}" && n=$((n + 1))
    done
  done
  printf '  共清理 %d 个留档项\n' "$n"
}

finish() {
  step "最终校验"
  if [ -f "$TARGET_EFI/OC/config.plist" ]; then
    plutil -lint "$TARGET_EFI/OC/config.plist" >/dev/null 2>&1 \
      && echo "  分区 config.plist 语法 OK ✓" \
      || { echo "  分区 config.plist 语法有误 ✗"; RC=1; }
  fi

  # 复查三码确实还在分区侧
  local spec key
  for spec in "${PROTECTED[@]}"; do
    key="${spec%%|*}"
    [ -n "$(read_key "$TARGET_EFI/OC/config.plist" "$key")" ] \
      || { echo "  ✗ $key 丢失！请立刻从备份回滚"; RC=1; }
  done
  [ "$RC" = 0 ] && echo "  三码四项仍在分区侧，未被覆盖 ✓"

  # 清理元数据
  local before after
  before="$(find "$TARGET_EFI" -name '._*' 2>/dev/null | wc -l | tr -d ' ')"
  clean_metadata
  after="$(find "$TARGET_EFI" -name '._*' 2>/dev/null | wc -l | tr -d ' ')"
  echo "  已清理 macOS 元数据: ._ 文件 $before -> $after"

  # ---- 端到端核验: 除 APPLE/ 外，分区必须与仓库逐文件一致 ----
  # 这一步能兜住「只同步了一半」的情况（例如漏掉 OC/OpenCore.efi）。
  local d leftover
  d="$({ diff -r -q -x '._*' -x '.DS_Store' \
              ${EXCL_ARGS[@]+"${EXCL_ARGS[@]}"} "$REPO_EFI/BOOT" "$TARGET_EFI/BOOT"
         diff -r -q -x '._*' -x '.DS_Store' -x 'APPLE' \
              ${EXCL_ARGS[@]+"${EXCL_ARGS[@]}"} "$REPO_EFI/OC" "$TARGET_EFI/OC"; } 2>&1)"
  # config.plist 两侧三码不同属预期，单独排除
  leftover="$(printf '%s\n' "$d" | grep -v 'config\.plist' | grep -v '^[[:space:]]*$')"
  if [ -n "$leftover" ]; then
    printf '%s\n' "$leftover" | while IFS= read -r line; do
      printf '  \033[31m残留差异\033[0m %s\n' "$line"
    done
    echo "  ✗ 分区与仓库仍存在未同步项"
    RC=1
  else
    echo "  分区与仓库逐文件一致 ✓（config.plist 仅三码不同，属预期）"
  fi

  if [ -n "$BK" ]; then
    echo
    echo "  备份位置: $BK/EFI-partition"
    echo "  回滚命令: cp -R \"$BK/EFI-partition\"/. \"$TARGET_EFI\"/"
  fi
  [ "$RC" = 0 ] || die "同步过程中存在问题，请检查上方输出"
}

# ---------------------------------------------------------------- 主流程

# 无论从哪条路径退出（含报错），都清掉临时目录
trap '[ -n "$WORK" ] && rm -rf "$WORK"' EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1 ;;
    -y|--yes)     ASSUME_YES=1 ;;
    -h|--help)    usage; exit 0 ;;
    diff|config|kexts|acpi|drivers|tools|all) MODE="$1" ;;
    *)            usage; die "未知参数: $1" ;;
  esac
  shift
done

[ -n "$MODE" ] || { usage; exit 1; }

load_lite
build_excl

preflight

if [ "$MODE" = "diff" ]; then
  do_diff
  exit 0
fi

# 要同步的目录（all 模式自动发现 OC 下的所有子目录）
if [ "$MODE" = "all" ]; then
  DIRS="BOOT"
  for d in "$REPO_EFI"/OC/*/; do
    [ -d "$d" ] || continue
    DIRS="$DIRS OC/$(basename "$d")"
  done
elif [ "$MODE" = "config" ]; then
  DIRS=""
elif [ "$MODE" = "kexts" ]; then
  DIRS="OC/Kexts"
elif [ "$MODE" = "acpi" ]; then
  DIRS="OC/ACPI"
elif [ "$MODE" = "drivers" ]; then
  DIRS="OC/Drivers"
elif [ "$MODE" = "tools" ]; then
  DIRS="OC/Tools"
fi

echo "模式: $MODE$([ "$DRY_RUN" = 1 ] && echo '  [dry-run]')"
echo "方向: $REPO_EFI  ->  $TARGET_EFI"

if [ "$DRY_RUN" != 1 ] && [ "$ASSUME_YES" != 1 ]; then
  echo
  warn "即将向 EFI 分区写入内容，会影响下一次开机。"
  printf '  确认继续？[y/N] '
  read -r ans
  case "$ans" in y|Y|yes|YES) ;; *) echo "已取消，未做任何改动。"; exit 0 ;; esac
fi

WORK="$(mktemp -d /tmp/sync-to-efi.XXXXXX)" || die "无法创建临时目录"

if [ "$DRY_RUN" != 1 ]; then
  make_backup
fi

for r in $DIRS; do
  sync_dir "$r"
done

if [ "$MODE" = "all" ]; then
  sync_oc_root_files
  step "清理分区上的留档项（esp-lite.txt）"
  prune_lite_exacts
fi

if [ "$MODE" = "config" ] || [ "$MODE" = "all" ]; then
  sync_config
fi

if [ "$DRY_RUN" != 1 ]; then
  finish
else
  step "dry-run 结束，未写入任何内容"
fi
