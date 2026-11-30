#!/bin/bash
# enable-usb-debug.sh — 只对 U 盘这份 EFI 打开 OpenCore 调试
#
# 做四件事（都只动 U 盘，内置盘保持安静）:
#   1. config: Target=67 / DisplayLevel=2147483714 / AppleDebug / ApplePanic /
#      DisableWatchDog，日志写到 ESP 根目录 opencore-YYYY-MM-DD-HH-MM-SS.txt
#   2. 二进制: 把 OpenCore.efi / BOOTx64.efi / OpenRuntime.efi / OpenCanopy.efi
#      换成同版本 DEBUG 构建。RELEASE 版编译时裁掉了 INFO/VERBOSE。
#   3. 排错配套开关:
#      PanicNoKextDump=false      panic 时保留 kext 列表
#      boot-args += -v keepsyms=1 内核阶段可见、符号可读
#      HideAuxiliary=false        菜单显示 Recovery / Reset NVRAM
#      PickerMode=Builtin         排错走文本菜单，不叠 OpenCanopy
#      Kernel.Block 关掉         无线 kext 全关时不再屏蔽原版 IOSkywalkFamily
#      EnableWriteUnprotector=false  Coffee Lake 交给 RebuildAppleMemoryMap
#   4. 剪枝: 删掉 Kernel.Add / ACPI.Add / UEFI.Drivers 里指向“ESP 上不存在文件”
#      的条目（旧版 config 残留的死条目）。OpenCore 会跳过它们但打印 warning，
#      DEBUG 日志里很扎眼，而且会把后面所有条目下标顶偏。目录不存在时不动。
#
# 版本安全: 用同版本 RELEASE 包里的 OpenCore.efi 与仓库 EFI 比 sha256，
#           不一致就拒绝写入，避免两个版本的引导文件混在一起。
#
# 用法:
#   sudo ./tools/enable-usb-debug.sh              # 开调试（config + DEBUG 二进制）
#   sudo ./tools/enable-usb-debug.sh --no-bin     # 只开 config，不换二进制
#   sudo ./tools/enable-usb-debug.sh --off        # 关调试（config + 拷回 RELEASE）
#   sudo ./tools/enable-usb-debug.sh -n           # 只看会改什么
#   sudo ./tools/enable-usb-debug.sh --clean-logs # 清 ESP 根目录旧日志
#   sudo ./tools/enable-usb-debug.sh --pkg PATH   # 指定 DEBUG 包
#   sudo ./tools/enable-usb-debug.sh -u disk6s1   # 指定 U 盘 ESP（默认自动识别外接盘）
#
# 日志位置: U 盘 ESP 根目录 opencore-*.txt
# --off 后 U 盘恢复 RELEASE 安静启动（ShowPicker/Timeout 不动）。

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_CFG="$REPO_DIR/EFI/OC/config.plist"

USB_DEV="${USB_DEV:-}"
MODE=on
DRY_RUN=0
CLEAN=0
WITH_BIN=1
PKG=""

DBG_KEYS=(AppleDebug ApplePanic DisableWatchDog DisplayDelay DisplayLevel Target)
DBG_FLAGS=(-bool -bool -bool -integer -integer -integer)
DBG_ON=(true true true 0 2147483714 67)
DBG_OFF=(false false false 0 2147483650 3)

# 包内路径 → U 盘内相对路径
BIN_RELS=(
  "EFI/OC/OpenCore.efi"
  "EFI/BOOT/BOOTx64.efi"
  "EFI/OC/Drivers/OpenRuntime.efi"
  "EFI/OC/Drivers/OpenCanopy.efi"
)

die()  { echo "错误: $*" >&2; exit 1; }
step() { echo; echo "[$1] $2"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --off)        MODE=off; shift ;;
    --on)         MODE=on; shift ;;
    --no-bin)     WITH_BIN=0; shift ;;
    --clean-logs) CLEAN=1; shift ;;
    --pkg)        PKG="$2"; shift 2 ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -u|--usb)     USB_DEV="$2"; shift 2 ;;
    -h|--help)    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "需要 root：sudo $0"

read_key() { plutil -extract "Misc.Debug.$2" raw -o - "$1" 2>/dev/null || true; }
read_ba() {
  python3 - "$1" <<'PY'
import sys, plistlib
d = plistlib.load(open(sys.argv[1], 'rb'))
ba = d['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82'].get('boot-args', b'')
print(ba.decode('utf-8', 'ignore') if isinstance(ba, bytes) else ba)
PY
}
mnt_of()   { diskutil info -plist "$1" 2>/dev/null | plutil -extract MountPoint raw -o - - 2>/dev/null || true; }

WORK="$(mktemp -d /tmp/usbdbg.XXXXXX)"
OWN_USB=0
USB_MNT=""

unmount_retry() {
  local dev="$1" i
  for i in 1 2 3 4 5; do
    [ -z "$(mnt_of "$dev")" ] && return 0
    diskutil unmount "$dev" >/dev/null 2>&1 || true
    sleep 1
  done
  [ -z "$(mnt_of "$dev")" ]
}

# 安全清理: 只要卷还挂在 $WORK 下就绝不删目录。
# 2026-11-30 的教训: unmount 被拒后 rm -rf 会把挂载中的 ESP 内容删空。
cleanup() {
  if [ "$OWN_USB" = 1 ]; then
    unmount_retry "$USB_DEV" || {
      echo "警告: $USB_DEV 仍在挂载，保留 ${WORK}（未删除任何内容）" >&2
      return 0
    }
  fi
  rm -rf "$WORK/dbg" 2>/dev/null || true
  rm -f "$WORK/config.plist.new" 2>/dev/null || true
  rmdir "$WORK/usb" 2>/dev/null || true
  rmdir "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

# ---- 0. 定位 DEBUG 包并校验版本 ----
if [ "$MODE" = on ] && [ "$WITH_BIN" = 1 ]; then
  step 0 "定位 OpenCore DEBUG 包"
  if [ -z "$PKG" ]; then
    PKG="$( { ls -t "$HOME"/Downloads/OpenCore-*-DEBUG.zip 2>/dev/null || true; } | head -n 1 )"
  fi
  if [ -z "$PKG" ] || [ ! -f "$PKG" ]; then
    die "找不到 DEBUG 包，用 --pkg 指定（例如 ~/Downloads/OpenCore-1.0.8-DEBUG.zip）"
  fi
  echo "  包: $PKG"

  PKG_BASE="$(basename "$PKG")"
  PKG_VER="$(echo "$PKG_BASE" | sed -nE 's/^OpenCore-([0-9]+\.[0-9]+\.[0-9]+)-DEBUG\.zip$/\1/p')"
  REL_PKG="$(dirname "$PKG")/OpenCore-${PKG_VER}-RELEASE.zip"

  if [ -n "$PKG_VER" ] && [ -f "$REL_PKG" ]; then
    repo_h="$(shasum -a 256 "$REPO_DIR/EFI/OC/OpenCore.efi" | cut -d' ' -f1)"
    rel_h=""
    if unzip -Z1 "$REL_PKG" 2>/dev/null | grep -qx "X64/EFI/OC/OpenCore.efi"; then
      rel_h="$(unzip -p "$REL_PKG" "X64/EFI/OC/OpenCore.efi" | shasum -a 256 | cut -d' ' -f1)"
    fi
    if [ -z "$rel_h" ]; then
      echo "  警告: 从 ${PKG_VER}-RELEASE 包读不到 OpenCore.efi，跳过版本比对"
    elif [ "$repo_h" != "$rel_h" ]; then
      die "版本不匹配: 仓库 EFI 与 ${PKG_VER}-RELEASE 不同源，拒绝混用"
    else
      echo "  版本校验: 仓库 EFI 与 ${PKG_VER}-RELEASE 逐字节一致 ✓"
    fi
  else
    echo "  警告: 同目录没有对应 RELEASE 包，无法交叉校验（请确认是 1.0.8）"
  fi
fi

# ---- 1. 挂载 U 盘 ESP ----
# 不写死盘号: U 盘重新插拔或重启后 disk 编号会变（同一天里 disk6s1 → disk2s1）。
# 未用 -u 指定时，取「外接物理盘上标记为 EFI 的分区」；仍要下面校验 config.plist。
if [ -z "$USB_DEV" ]; then
  for d in $(diskutil list | awk '/\(external, physical\)/ {gsub("/dev/", "", $1); print $1}'); do
    cand="$(diskutil list "/dev/$d" 2>/dev/null | awk '$2 == "EFI" && $3 == "EFI" {print $NF; exit}')"
    if [ -n "$cand" ]; then USB_DEV="$cand"; break; fi
  done
  [ -n "$USB_DEV" ] || die "找不到外接盘的 EFI 分区，请用 -u 指定，例如 -u disk6s1"
  echo "  自动识别: $USB_DEV"
fi

step 1 "挂载 U 盘 ESP（${USB_DEV}）"

USB_MNT="$(mnt_of "$USB_DEV")"
if [ -n "$USB_MNT" ]; then
  echo "  已挂载: $USB_MNT"
else
  USB_MNT="$WORK/usb"
  mkdir -p "$USB_MNT"
  if diskutil mount -mountPoint "$USB_MNT" "$USB_DEV" >/dev/null 2>&1; then
    OWN_USB=1
    echo "  挂载: $USB_DEV → $USB_MNT"
  else
    die "挂载 $USB_DEV 失败。ESP 挂载需要 root，确认用 sudo 运行；再不行先 diskutil verifyVolume $USB_DEV"
  fi
fi

USB_CFG="$USB_MNT/EFI/OC/config.plist"
[ -f "$USB_CFG" ] || die "$USB_DEV 上没有 EFI/OC/config.plist，先用 tools/make-usb-installer.sh 制作安装盘"
[ -f "$REPO_CFG" ] || die "找不到仓库母版: $REPO_CFG"

# ---- 1b. 可选: 清旧日志（ESP 只有 209MB） ----
if [ "$CLEAN" = 1 ]; then
  echo
  echo "[1b] 清理 ESP 根目录的 opencore 日志"
  if [ "$DRY_RUN" = 1 ]; then
    echo "  [dry-run] 将删除 $USB_MNT/opencore-*.txt"
  else
    N=0
    for f in "$USB_MNT"/opencore-*.txt; do
      [ -e "$f" ] || continue
      if rm -f "$f" 2>/dev/null; then
        N=$((N + 1))
      else
        echo "  删除失败: $f" >&2
      fi
    done
    echo "  已删除 ${N} 个"
  fi
fi

# ---- 2. 现状 ----
step 2 "当前状态"
printf '  %-16s %s\n' \
  AppleDebug       "$(read_key "$USB_CFG" AppleDebug)" \
  ApplePanic       "$(read_key "$USB_CFG" ApplePanic)" \
  DisableWatchDog  "$(read_key "$USB_CFG" DisableWatchDog)" \
  DisplayDelay     "$(read_key "$USB_CFG" DisplayDelay)" \
  DisplayLevel     "$(read_key "$USB_CFG" DisplayLevel)" \
  Target           "$(read_key "$USB_CFG" Target)"
OC_NOW="$(stat -f%z "$USB_MNT/EFI/OC/OpenCore.efi" 2>/dev/null || echo 0)"
echo "  OpenCore.efi     ${OC_NOW} 字节"

if [ "$MODE" = on ]; then
  VALS=("${DBG_ON[@]}")
  echo
  echo "  目标: 打开（Target 67 / DisplayLevel 2147483714 / AppleDebug / ApplePanic / DisableWatchDog）"
  [ "$WITH_BIN" = 1 ] && echo "        并把四个引导文件换成 DEBUG 构建"
else
  VALS=("${DBG_OFF[@]}")
  echo
  echo "  目标: 关闭（Target 3 / DisplayLevel 2147483650）"
  [ "$WITH_BIN" = 1 ] && echo "        并从仓库拷回 RELEASE 引导文件"
fi

for i in "${!DBG_KEYS[@]}"; do
  rv="$(plutil -extract "Misc.Debug.${DBG_KEYS[$i]}" raw -o - "$REPO_CFG" 2>/dev/null || true)"
  if [ -n "$rv" ] && [ "$rv" != "${DBG_OFF[$i]}" ]; then
    echo "  注意: 仓库母版 ${DBG_KEYS[$i]}=${rv}，脚本内置关闭值是 ${DBG_OFF[$i]}"
  fi
done

# ---- 3. config ----
step 3 "config.plist（调试开关 + 内核参数 + 两处不一致）"

TMP="$WORK/config.plist.new"
cp "$USB_CFG" "$TMP" || die "复制 U 盘 config.plist 失败"

python3 - "$TMP" "$MODE" "$REPO_CFG" "$USB_MNT" <<'PY'
import sys, os, plistlib

cfg, mode, repo, usb_root = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(cfg, 'rb') as f:
    d = plistlib.load(f)
with open(repo, 'rb') as f:
    r = plistlib.load(f)

GUID = '7C436110-AB2A-4BBB-A880-FE41995C9F82'
changes = []

def sub(tree, *path):
    cur = tree
    for k in path:
        cur = cur.setdefault(k, {})
    return cur

def setv(target, key, new, label):
    old = target.get(key)
    if old != new:
        changes.append(f"{label}: {old} -> {new}")
        target[key] = new

# 1) Misc.Debug 六键
dbg = sub(d, 'Misc', 'Debug')
rdbg = r.get('Misc', {}).get('Debug', {})
on_dbg = {'AppleDebug': True, 'ApplePanic': True, 'DisableWatchDog': True,
          'DisplayDelay': 0, 'DisplayLevel': 2147483714, 'Target': 67}
for k, v in on_dbg.items():
    setv(dbg, k, v if mode == 'on' else rdbg.get(k, v), f"Misc.Debug.{k}")

# 2) panic 时保留 kext 列表（排错必需）
kq = sub(d, 'Kernel', 'Quirks')
rkq = r.get('Kernel', {}).get('Quirks', {})
setv(kq, 'PanicNoKextDump',
     False if mode == 'on' else rkq.get('PanicNoKextDump', True),
     'Kernel.Quirks.PanicNoKextDump')

# 3) Coffee Lake: 内存映射交给 RebuildAppleMemoryMap，WriteProtector 多余
bq = sub(d, 'Booter', 'Quirks')
rbq = r.get('Booter', {}).get('Quirks', {})
setv(bq, 'EnableWriteUnprotector',
     False if mode == 'on' else rbq.get('EnableWriteUnprotector', True),
     'Booter.Quirks.EnableWriteUnprotector')

# 4) 菜单显示辅助条目（Recovery / Reset NVRAM），排错用文本菜单
bt = sub(d, 'Misc', 'Boot')
rbt = r.get('Misc', {}).get('Boot', {})
if mode == 'on':
    setv(bt, 'HideAuxiliary', False, 'Misc.Boot.HideAuxiliary')
    setv(bt, 'PickerMode', 'Builtin', 'Misc.Boot.PickerMode')
else:
    setv(bt, 'HideAuxiliary', rbt.get('HideAuxiliary', True), 'Misc.Boot.HideAuxiliary')
    setv(bt, 'PickerMode', rbt.get('PickerMode', 'External'), 'Misc.Boot.PickerMode')

# 5) 无线 kext 全关时，Block 原版 IOSkywalkFamily 是半套状态
blk = d.get('Kernel', {}).get('Block', [])
rblk = r.get('Kernel', {}).get('Block', [])
for e in blk:
    if e.get('Identifier') == 'com.apple.iokit.IOSkywalkFamily':
        if mode == 'on':
            target = False
        else:
            target = True
            for x in rblk:
                if x.get('Identifier') == e['Identifier']:
                    target = x.get('Enabled', True)
                    break
        setv(e, 'Enabled', target, 'Kernel.Block[IOSkywalkFamily].Enabled')

# 6) boot-args: 开调试时补 -v / keepsyms=1，关闭时整体还原
nv = sub(d, 'NVRAM', 'Add')
rnv = r.get('NVRAM', {}).get('Add', {})
if mode == 'on':
    raw = nv.get(GUID, {}).get('boot-args', b'')
    old = raw.decode('utf-8', 'ignore') if isinstance(raw, bytes) else str(raw)
    parts = old.split()
    # 调试开关统一排在最前（-v keepsyms=1 igfxonln=1），与上游仓库写法一致。
    # 内核按 token 扫描 boot-args，顺序不影响行为，这里只是为了可读与 diff 稳定。
    dbg = ['-v', 'keepsyms=1']
    rest = [p for p in parts if p not in dbg]
    new = ' '.join(dbg + rest).strip()
    if old != new:
        changes.append(f"NVRAM.boot-args: {old!r} -> {new!r}")
        nv.setdefault(GUID, {})['boot-args'] = new.encode()
else:
    ref_ba = rnv.get(GUID, {}).get('boot-args')
    if ref_ba is not None:
        cur = nv.get(GUID, {}).get('boot-args', b'')
        if cur != ref_ba:
            changes.append("NVRAM.boot-args: 还原为仓库母版值")
            nv.setdefault(GUID, {})['boot-args'] = ref_ba

# 7) 剪掉指向“ESP 上不存在的文件”的条目
#    U 盘的 config 可能是旧版（例如还留着已删除的 IntelBluetooth*、AirportItlwm），
#    条目在、目录没了。OpenCore 会跳过但打印 warning，DEBUG 日志里很扎眼，
#    而且会把后面所有条目下标顶偏。只在该目录确实存在时才剪，避免误清空。
def prune(seq, base_rel, key, label):
    base = os.path.join(usb_root, base_rel)
    if not os.path.isdir(base) or not seq:
        return seq
    keep, gone = [], []
    for e in seq:
        rel = e.get(key, '')
        (keep if rel and os.path.exists(os.path.join(base, rel)) else gone).append(e)
    if gone:
        names = [e.get(key, '?') for e in gone]
        changes.append(f"{label}: 删除 {len(gone)} 条指向缺失文件的条目 -> {', '.join(names)}")
    return keep

d['Kernel']['Add'] = prune(d.get('Kernel', {}).get('Add', []),
                            'EFI/OC/Kexts', 'BundlePath', 'Kernel.Add')
d['ACPI']['Add'] = prune(d.get('ACPI', {}).get('Add', []),
                         'EFI/OC/ACPI', 'Path', 'ACPI.Add')
d['UEFI']['Drivers'] = prune(d.get('UEFI', {}).get('Drivers', []),
                             'EFI/OC/Drivers', 'Path', 'UEFI.Drivers')

with open(cfg, 'wb') as f:
    plistlib.dump(d, f, fmt=plistlib.FMT_XML, sort_keys=True)

if changes:
    for c in changes:
        print('  ' + c)
else:
    print('  已经是目标状态，无需改动')
PY

plutil -lint "$TMP" >/dev/null 2>&1 || die "生成的 config.plist 语法无效，已中止"

for i in "${!DBG_KEYS[@]}"; do
  [ "$(read_key "$TMP" "${DBG_KEYS[$i]}")" = "${VALS[$i]}" ] \
    || die "复核失败: ${DBG_KEYS[$i]}"
done

if [ "$MODE" = on ]; then
  [ "$(plutil -extract Kernel.Quirks.PanicNoKextDump raw -o - "$TMP")" = false ] \
    || die "复核失败: PanicNoKextDump"
  [ "$(plutil -extract Booter.Quirks.EnableWriteUnprotector raw -o - "$TMP")" = false ] \
    || die "复核失败: EnableWriteUnprotector"
  [ "$(plutil -extract Misc.Boot.HideAuxiliary raw -o - "$TMP")" = false ] \
    || die "复核失败: HideAuxiliary"
  [ "$(plutil -extract Misc.Boot.PickerMode raw -o - "$TMP")" = Builtin ] \
    || die "复核失败: PickerMode"
  [ "$(plutil -extract Kernel.Block.0.Enabled raw -o - "$TMP")" = false ] \
    || die "复核失败: Kernel.Block"
  if ! python3 - "$TMP" <<'PY'
import sys, plistlib
d = plistlib.load(open(sys.argv[1], 'rb'))
ba = d['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82'].get('boot-args', b'')
ba = ba.decode('utf-8', 'ignore') if isinstance(ba, bytes) else str(ba)
parts = ba.split()
sys.exit(0 if ('-v' in parts and 'keepsyms=1' in parts) else 1)
PY
  then
    die "复核失败: boot-args 缺少 -v / keepsyms=1"
  fi
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "  [dry-run] 未写入"
else
  cp "$TMP" "$USB_CFG" || die "写入 $USB_CFG 失败"
  echo "  已写入并复核通过"
fi

# ---- 4. 引导文件 ----
if [ "$MODE" = on ] && [ "$WITH_BIN" = 1 ]; then
  step 4 "换入 DEBUG 引导文件"
  mkdir -p "$WORK/dbg"
  for rel in "${BIN_RELS[@]}"; do
    base="$(basename "$rel")"
    out="$WORK/dbg/$base"
    if ! unzip -p "$PKG" "X64/$rel" > "$out" 2>/dev/null || [ ! -s "$out" ]; then
      if ! unzip -p "$PKG" "$rel" > "$out" 2>/dev/null || [ ! -s "$out" ]; then
        die "DEBUG 包里找不到 $rel"
      fi
    fi
    sz="$(stat -f%z "$out")"
    [ "$sz" -gt 1000 ] || die "$base 解出来是空文件"
    printf '  %-18s %s 字节\n' "$base" "$sz"
  done

  OC_SZ="$(stat -f%z "$WORK/dbg/OpenCore.efi")"
  [ "$OC_SZ" -gt 700000 ] || die "OpenCore.efi 只有 ${OC_SZ} 字节，不像 DEBUG 构建，已中止"

  if [ "$DRY_RUN" = 1 ]; then
    echo "  [dry-run] 未写入"
  else
    for rel in "${BIN_RELS[@]}"; do
      base="$(basename "$rel")"
      cp "$WORK/dbg/$base" "$USB_MNT/$rel" || die "写入 $rel 失败"
      a="$(shasum -a 256 "$WORK/dbg/$base" | cut -d' ' -f1)"
      b="$(shasum -a 256 "$USB_MNT/$rel" | cut -d' ' -f1)"
      [ "$a" = "$b" ] || die "写入后校验失败: $rel"
    done
    echo "  四个文件已写入并逐字节校验 ✓"
  fi

elif [ "$MODE" = off ] && [ "$WITH_BIN" = 1 ]; then
  step 4 "拷回 RELEASE 引导文件"
  if [ "$DRY_RUN" = 1 ]; then
    for rel in "${BIN_RELS[@]}"; do
      if [ -f "$REPO_DIR/$rel" ]; then
        echo "  [dry-run] $(basename "$rel")"
      fi
    done
    echo "  [dry-run] 未写入"
  else
    for rel in "${BIN_RELS[@]}"; do
      if [ ! -f "$REPO_DIR/$rel" ]; then
        echo "  跳过（仓库没有）: $rel"
        continue
      fi
      cp "$REPO_DIR/$rel" "$USB_MNT/$rel" || die "写入 $rel 失败"
      echo "  $(basename "$rel")"
    done
    echo "  已恢复为仓库里的 RELEASE 版本"
  fi
else
  step 4 "跳过引导文件（--no-bin）"
fi

if [ "$DRY_RUN" = 1 ]; then
  echo
  echo "[dry-run] 完成，U 盘未改动"
  exit 0
fi
sync

# ---- 5. 结果 ----
step 5 "完成"
printf '  %-16s %s\n' \
  AppleDebug       "$(read_key "$USB_CFG" AppleDebug)" \
  ApplePanic       "$(read_key "$USB_CFG" ApplePanic)" \
  DisableWatchDog  "$(read_key "$USB_CFG" DisableWatchDog)" \
  DisplayLevel     "$(read_key "$USB_CFG" DisplayLevel)" \
  Target           "$(read_key "$USB_CFG" Target)"
OC_SIZE="$(stat -f%z "$USB_MNT/EFI/OC/OpenCore.efi" 2>/dev/null || echo 0)"
echo "  OpenCore.efi     ${OC_SIZE} 字节"

printf '  %-24s %s\n' \
  "PanicNoKextDump"        "$(plutil -extract Kernel.Quirks.PanicNoKextDump raw -o - "$USB_CFG" 2>/dev/null || echo '—')" \
  "EnableWriteUnprotector" "$(plutil -extract Booter.Quirks.EnableWriteUnprotector raw -o - "$USB_CFG" 2>/dev/null || echo '—')" \
  "HideAuxiliary"          "$(plutil -extract Misc.Boot.HideAuxiliary raw -o - "$USB_CFG" 2>/dev/null || echo '—')" \
  "PickerMode"             "$(plutil -extract Misc.Boot.PickerMode raw -o - "$USB_CFG" 2>/dev/null || echo '—')" \
  "Block/IOSkywalkFamily"  "$(plutil -extract Kernel.Block.0.Enabled raw -o - "$USB_CFG" 2>/dev/null || echo '—')" \
  "boot-args"              "$(read_ba "$USB_CFG")"

LOGS=$( { ls "$USB_MNT"/opencore-*.txt 2>/dev/null || true; } | wc -l | tr -d ' ')
echo "  ESP 根目录日志   ${LOGS} 个"
echo
if [ "$MODE" = on ]; then
  echo "下一步: 重启 → F10 选 U 盘 → 进 OpenCore 菜单，日志写到 U 盘 ESP 根目录。"
  echo "看日志: diskutil mount ${USB_DEV} && ls /Volumes/EFI/opencore-*.txt"
  echo "关调试: sudo $0 --off    （同时把引导文件还原成 RELEASE）"
else
  echo "调试已关闭，U 盘恢复为 RELEASE 安静启动。旧日志可用 --clean-logs 清理。"
fi
