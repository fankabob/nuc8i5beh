#!/bin/bash
# fix-usb-smbios.sh — 把真机三码写入 U 盘的 OpenCore 配置
#
# 背景:
#   make-usb-installer.sh 用 cp -R 全量复制仓库 EFI，会把仓库里那套
#   "公开/占位三码"一起带过去，导致 U 盘启动时机器上报成另一台 Mac。
#   正确做法与 sync-to-efi.sh 一致：以仓库 config.plist 为底，
#   强制把内置盘 ESP 上正在使用的四个字段覆盖进去。
#
# 用法:
#   sudo ./tools/fix-usb-smbios.sh              # 修正 U 盘
#   sudo ./tools/fix-usb-smbios.sh -n           # 只看会改什么
#   sudo ./tools/fix-usb-smbios.sh -i disk0s1 -u disk6s1
#
# 改四码: SystemSerialNumber / MLB / SystemUUID / ROM
# 另设 U 盘专用引导开关: ShowPicker=true / Timeout=5（内置盘是 false/0 直进系统，
# 安装盘必须看得见选择器，否则按 F10 选 U 盘后会直接跳默认条目）
# 顺带清理 U 盘上不该存在的 config*.plist 备份文件。

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_CFG="$REPO_DIR/EFI/OC/config.plist"

INTERNAL_DEV="${INTERNAL_DEV:-disk0s1}"
USB_DEV="${USB_DEV:-disk6s1}"
DRY_RUN=0

PROTECTED=(
  "PlatformInfo.Generic.SystemSerialNumber|string"
  "PlatformInfo.Generic.MLB|string"
  "PlatformInfo.Generic.SystemUUID|string"
  "PlatformInfo.Generic.ROM|data"
)

die()  { echo "错误: $*" >&2; exit 1; }
step() { echo; echo "[$1] $2"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1; shift ;;
    -i|--internal) INTERNAL_DEV="$2"; shift 2 ;;
    -u|--usb)      USB_DEV="$2"; shift 2 ;;
    -h|--help)     sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "需要 root：sudo $0"

read_key() { plutil -extract "$2" raw -o - "$1" 2>/dev/null || true; }
mask() {
  local v="$1"
  local n=${#v}
  if [ "$n" -gt 8 ]; then printf '%s…%s' "${v:0:4}" "${v: -4}"; else printf '%s' "$v"; fi
}
mnt_of() { diskutil info -plist "$1" 2>/dev/null | plutil -extract MountPoint raw - 2>/dev/null || true; }

WORK="$(mktemp -d /tmp/fix-usb.XXXXXX)"
OWN_INT=0; OWN_USB=0

# 卸载重试。mdsync / Spotlight 会短暂占用 ESP 导致 unmount 被拒，
# 必须重试到设备真的脱离挂载表为止。
unmount_retry() {
  local dev="$1" i
  for i in 1 2 3 4 5; do
    [ -z "$(mnt_of "$dev")" ] && return 0
    diskutil unmount "$dev" >/dev/null 2>&1 || true
    sleep 1
  done
  [ -z "$(mnt_of "$dev")" ]
}

# 安全清理：只要设备还挂在 $WORK 下，绝不 rm -rf $WORK。
# 2026-11-30 事故：unmount 被 mdsync 拒绝后仍执行 rm -rf，把挂在里面的
# U 盘 ESP 内容整个删空（rm 不认挂载边界，会递归进卷里删文件）。
cleanup() {
  local ok=1
  [ "$OWN_INT" = 1 ] && { unmount_retry "$INTERNAL_DEV" || ok=0; }
  [ "$OWN_USB" = 1 ] && { unmount_retry "$USB_DEV" || ok=0; }
  if [ "$ok" = 0 ]; then
    echo "警告: ESP 仍在挂载，保留工作目录 ${WORK}（未删除任何内容）" >&2
    return 0
  fi
  rm -rf "$WORK" 2>/dev/null || true
  return 0
}
trap cleanup EXIT

# ---- 1. 定位两个 ESP ----
step 1 "定位 ESP"

INT_MNT="$(mnt_of "$INTERNAL_DEV")"
if [ -z "$INT_MNT" ]; then
  INT_MNT="$WORK/int"; mkdir -p "$INT_MNT"
  diskutil mount -mountPoint "$INT_MNT" "$INTERNAL_DEV" >/dev/null \
    || die "挂载 $INTERNAL_DEV 失败"
  OWN_INT=1
fi
echo "  内置: $INTERNAL_DEV → $INT_MNT"

USB_MNT="$(mnt_of "$USB_DEV")"
if [ -z "$USB_MNT" ]; then
  USB_MNT="$WORK/usb"; mkdir -p "$USB_MNT"
  diskutil mount -mountPoint "$USB_MNT" "$USB_DEV" >/dev/null \
    || die "挂载 $USB_DEV 失败"
  OWN_USB=1
fi
echo "  U 盘: $USB_DEV → $USB_MNT"

INT_CFG="$INT_MNT/EFI/OC/config.plist"
USB_CFG="$USB_MNT/EFI/OC/config.plist"
USB_OC="$USB_MNT/EFI/OC"

[ -f "$REPO_CFG" ] || die "找不到仓库 config.plist: $REPO_CFG"
[ -f "$INT_CFG" ]  || die "$INTERNAL_DEV 上没有 EFI/OC/config.plist"

# ---- 1b. U 盘 ESP 缺 OpenCore 时从仓库重建 ----
if [ ! -f "$USB_CFG" ]; then
  step 1b "U 盘 ESP 上没有 EFI/OC/config.plist，从仓库重建"
  if [ "$DRY_RUN" = 1 ]; then
    echo "  [dry-run] 会把 $REPO_DIR/EFI 完整拷到 $USB_MNT/EFI"
  else
    rm -rf "$USB_MNT/EFI"
    cp -R "$REPO_DIR/EFI" "$USB_MNT/EFI" || die "拷贝仓库 EFI 到 U 盘失败"
    sync
    echo "  已重建: $(find "$USB_MNT/EFI" -type f | wc -l | tr -d ' ') 个文件"
  fi
  [ -f "$USB_CFG" ] || [ "$DRY_RUN" = 1 ] || die "重建后仍找不到 $USB_CFG"
fi

# ---- 2. 读取真机三码 ----
step 2 "读取真机三码（${INTERNAL_DEV}，正在使用的那套）"

declare -a KEYS=() FLAGS=() VALS=()
for spec in "${PROTECTED[@]}"; do
  key="${spec%%|*}"; type="${spec##*|}"
  val="$(read_key "$INT_CFG" "$key")"
  [ -n "$val" ] || die "内置盘 $key 为空，拒绝写入（避免写空值）"
  if [ "$type" = "data" ]; then flag="-data"; else flag="-string"; fi
  KEYS+=("$key"); FLAGS+=("$flag"); VALS+=("$val")
  printf '  %-22s %s\n' "${key##*.}" "$(mask "$val")"
done

USB_SERIAL="$(read_key "$USB_CFG" "PlatformInfo.Generic.SystemSerialNumber")"
if [ "$USB_SERIAL" = "${VALS[0]}" ]; then
  echo
  echo "  U 盘序列号已经与真机一致，无需修改。"
  NEED_WRITE=0
else
  echo
  echo "  U 盘当前序列号: ${USB_SERIAL:-未知}（与真机不同）"
  NEED_WRITE=1
fi

# ---- 3. 以仓库版为底，覆盖四个字段 ----
step 3 "生成新的 config.plist（仓库版为底 + 真机三码）"

TMP="$WORK/config.plist.new"
cp "$REPO_CFG" "$TMP" || die "复制仓库 config.plist 失败"

for i in "${!KEYS[@]}"; do
  plutil -replace "${KEYS[$i]}" "${FLAGS[$i]}" "${VALS[$i]}" "$TMP" >/dev/null \
    || die "写入 ${KEYS[$i]} 失败"
done

plutil -lint "$TMP" >/dev/null 2>&1 || die "生成的 config.plist 语法无效，已中止"

for i in "${!KEYS[@]}"; do
  [ "$(read_key "$TMP" "${KEYS[$i]}")" = "${VALS[$i]}" ] \
    || die "复核失败: ${KEYS[$i]} 未被正确写入"
done
echo "  复核: 四个字段等于真机值 ✓"

# 与内置盘对比：三码 4 行 + 已清理的死条目属预期差异；
# 其余差异说明内置盘落后于仓库，需要 sudo tools/sync-to-efi.sh
EXTRA="$(diff <(plutil -convert xml1 -o - "$INT_CFG") \
              <(plutil -convert xml1 -o - "$TMP") 2>/dev/null | grep -c '^[<>]' || true)"
echo "  与内置盘相比: ${EXTRA} 行差异（三码 + 已清理条目属预期）"

# ---- 4. 写入 U 盘 ----
step 4 "写入 U 盘"

# U 盘专用引导开关：内置盘是 ShowPicker=false / Timeout=0（开机直进系统），
# 安装盘照抄这个值会导致「按 F10 选 U 盘后看不到菜单」。只改 U 盘侧。
BOOT_KEYS=(Misc.Boot.ShowPicker Misc.Boot.Timeout)
BOOT_FLAGS=(-bool -integer)
BOOT_VALS=(true 5)

if [ "$DRY_RUN" = 1 ]; then
  echo "  [dry-run] 未写入。将设置 SMBIOS 四码 + ShowPicker=true / Timeout=5"
  exit 0
fi

if [ "$NEED_WRITE" = 1 ]; then
  cp "$TMP" "$USB_CFG" || die "写入 U 盘 config.plist 失败"
  echo "  已写入 $USB_CFG"
else
  echo "  SMBIOS 四码已一致，跳过重写"
fi

for i in "${!BOOT_KEYS[@]}"; do
  plutil -replace "${BOOT_KEYS[$i]}" "${BOOT_FLAGS[$i]}" "${BOOT_VALS[$i]}" "$USB_CFG" >/dev/null \
    || die "设置 ${BOOT_KEYS[$i]} 失败"
done
echo "  引导器: ShowPicker=$(read_key "$USB_CFG" Misc.Boot.ShowPicker) / Timeout=$(read_key "$USB_CFG" Misc.Boot.Timeout) 秒"
sync

# ---- 5. 清理多余文件 ----
step 5 "清理 U 盘上的配置备份 / 补齐变体配置"

# 只删 config.plist.bak.*（本地时间戳备份，仓库里被 .gitignore 排除，不该外带）。
# config-双系统*.plist / config-intel网卡.plist 应与内置盘一致，缺了就补齐。
shopt -s nullglob
JUNK=("$USB_OC"/config.plist.bak.*)
if [ ${#JUNK[@]} -eq 0 ]; then
  echo "  无多余备份"
else
  for f in "${JUNK[@]}"; do
    echo "  删除 $(basename "$f")"
    rm -f "$f"
  done
fi

VARIANTS=("$INT_MNT"/EFI/OC/config-*.plist)
if [ ${#VARIANTS[@]} -eq 0 ]; then
  echo "  内置盘没有变体配置"
else
  ADDED=0
  for f in "${VARIANTS[@]}"; do
    b="$(basename "$f")"
    if [ ! -f "$USB_OC/$b" ]; then
      cp "$f" "$USB_OC/$b" && echo "  补齐 $b"
      ADDED=1
    fi
  done
  [ "$ADDED" = 0 ] && echo "  变体配置已齐"
fi
shopt -u nullglob

# ---- 6. 复核 ----
step 6 "复核"

FAIL=0
for i in "${!KEYS[@]}"; do
  cur="$(read_key "$USB_CFG" "${KEYS[$i]}")"
  if [ "$cur" = "${VALS[$i]}" ]; then
    printf '  OK   %-22s %s\n' "${KEYS[$i]##*.}" "$(mask "$cur")"
  else
    printf '  不符 %-22s %s\n' "${KEYS[$i]##*.}" "${cur:-空}"
    FAIL=1
  fi
done

if [ "$FAIL" = 0 ]; then
  echo
  echo "完成。U 盘启动时会以本机身份出现（序列号与内置盘一致）。"
else
  die "复核未通过"
fi

# 引导开关与 Wi-Fi 状态（仅报告，不改动）
echo
echo "引导开关: ShowPicker=$(read_key "$USB_CFG" Misc.Boot.ShowPicker) / Timeout=$(read_key "$USB_CFG" Misc.Boot.Timeout) 秒"
WIFI_ON="$(plutil -convert xml1 -o - "$USB_CFG" 2>/dev/null | awk '
  /<key>BundlePath<\/key>/ { getline; gsub(/.*<string>|<.string>.*/, ""); path=$0 }
  /<key>Enabled<\/key>/ {
    getline
    if (path ~ /AirportBrcmFixup|IOSkywalkFamily|IO80211FamilyLegacy/ && $0 ~ /true/) print path
    path = ""
  }')"
if [ -z "$WIFI_ON" ]; then
  echo "Wi-Fi 驱动: 全部关闭（装机不依赖网络；装完按需在仓库侧开启）"
else
  echo "Wi-Fi 驱动: 有启用项 → $(echo "$WIFI_ON" | tr '\n' ' ')"
fi

if [ "$OWN_USB" = 1 ]; then
  if unmount_retry "$USB_DEV"; then
    OWN_USB=0
  else
    echo "提示: U 盘仍在挂载，稍后由清理阶段重试卸载。" >&2
  fi
fi
