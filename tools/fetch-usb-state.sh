#!/bin/bash
# fetch-usb-state.sh — 把 U 盘 ESP 的引导状态与 OpenCore 日志导出成普通文件，
# 供 AI/人工直接读取（挂载需要 root，读文件不需要）。
#
# 用法:
#   sudo ./tools/fetch-usb-state.sh             # 自动找 U 盘 ESP
#   sudo ./tools/fetch-usb-state.sh disk6s1     # 指定分区
#
# 产物: ~/oc-state/<时间戳>/
#   config-keys.txt   关键开关现值（不含三码，安全）
#   binaries.txt      四个引导文件的字节数/sha256，并判定 RELEASE 还是 DEBUG
#   logs/             opencore-*.txt（有多少拷多少）
#   summary.txt       卷信息、空间、日志数量
#
# 只读语义: 只挂载、只复制、不改 U 盘上任何内容（除了系统自动的 Spotlight 元数据）。

set -u

die() { echo "错误: $*" >&2; exit 1; }
step() { echo; echo "[$1] $2"; }

[ "$(id -u)" = 0 ] || die "需要 root：sudo ./tools/fetch-usb-state.sh"

# ---- 0. 解析归属用户（sudo 后的 HOME 不可靠）----
OWNER="${SUDO_USER:-root}"
OWNER_HOME="$(eval echo "~${OWNER}" 2>/dev/null)"
[ -d "$OWNER_HOME" ] || OWNER_HOME="$HOME"
OUT="${OWNER_HOME}/oc-state/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT/logs" || die "无法创建 $OUT"

# ---- 1. 定位 U 盘 ESP ----
step 0 "定位 U 盘 ESP"
ESP="${1:-}"
if [ -z "$ESP" ]; then
  # 外接物理盘上的 EFI 分区
  for d in $(diskutil list | awk '/\(external, physical\)/ {gsub("/dev/", ""); print $1}'); do
    cand="$(diskutil list "/dev/${d}" 2>/dev/null | awk '$2 == "EFI" && $3 == "EFI" {print $NF; exit}')"
    if [ -n "$cand" ]; then ESP="$cand"; break; fi
  done
fi
[ -n "${ESP:-}" ] || die "没找到 U 盘 ESP，请手动指定：sudo ./tools/fetch-usb-state.sh disk6s1"
echo "  分区: $ESP"
diskutil info "$ESP" >/dev/null 2>&1 || die "$ESP 不存在"

# ---- 2. 挂载 ----
step 1 "挂载"
WROOT="/tmp/ocusb.$$"
MNT="$WROOT/usb"
mkdir -p "$MNT"
if ! diskutil mount -mountPoint "$MNT" "$ESP" >/dev/null 2>&1; then
  # 已挂在别处时 diskutil 会忽略 -mountPoint，回退到它的实际挂载点
  EXIST="$(diskutil info -plist "$ESP" 2>/dev/null | plutil -extract MountPoint raw -o - - 2>/dev/null || true)"
  if [ -n "$EXIST" ] && [ -d "$EXIST" ]; then
    echo "  已在 $EXIST，直接复用"
    MNT="$EXIST"
  else
    rmdir "$MNT" 2>/dev/null || true
    rmdir "$WROOT" 2>/dev/null || true
    die "挂载失败（卷可能脏，先 diskutil verifyVolume $ESP）"
  fi
else
  echo "  挂载: $ESP → $MNT"
fi

[ -f "$MNT/EFI/OC/config.plist" ] || echo "  警告: ESP 里没有 EFI/OC/config.plist"

# ---- 3. 关键开关 ----
step 2 "关键开关（不含三码）"
CFG="$MNT/EFI/OC/config.plist"
KEYS="Misc.Debug.AppleDebug Misc.Debug.ApplePanic Misc.Debug.DisableWatchDog
Misc.Debug.DisplayDelay Misc.Debug.DisplayLevel Misc.Debug.Target
Misc.Boot.ShowPicker Misc.Boot.Timeout Misc.Boot.HideAuxiliary Misc.Boot.PickerMode
Kernel.Quirks.PanicNoKextDump Booter.Quirks.EnableWriteUnprotector
Kernel.Block.0.Identifier Kernel.Block.0.Enabled"
{
  echo "# $ESP  ${ESP}  $(date)"
  for k in $KEYS; do
    printf '%-32s %s\n' "$k" "$(plutil -extract "$k" raw -o - "$CFG" 2>/dev/null || echo '(无此键)')"
  done
  echo
  printf '%-32s %s\n' "boot-args" "$(python3 -c "
import plistlib,sys
d=plistlib.load(open(sys.argv[1],'rb'))
v=d.get('NVRAM',{}).get('Add',{}).get('7C436110-AB2A-4BBB-A880-FE41995C9F82',{}).get('boot-args',b'')
print(v.decode('utf-8','replace') if isinstance(v,bytes) else v)
" "$CFG" 2>/dev/null || echo '(空)')"
} > "$OUT/config-keys.txt"
cat "$OUT/config-keys.txt"

# ---- 3b. 全量差异（U 盘 vs 仓库母版）----
step 2b "全量差异（调试改动会在这里出现）"
REPO_EARLY="$(cd "$(dirname "$0")/.." && pwd)"
if [ -f "$REPO_EARLY/EFI/OC/config.plist" ]; then
  python3 - "$CFG" "$REPO_EARLY/EFI/OC/config.plist" "$OUT/config-diff.txt" <<'PY'
import sys, plistlib
usb_p, repo_p, out_p = sys.argv[1], sys.argv[2], sys.argv[3]
def flat(d, pre='', o=None):
    if o is None: o = {}
    if isinstance(d, dict):
        for k, v in d.items(): flat(v, f'{pre}.{k}' if pre else str(k), o)
    elif isinstance(d, list):
        for i, v in enumerate(d): flat(v, f'{pre}[{i}]', o)
    else:
        o[pre] = d
    return o
u = flat(plistlib.load(open(usb_p, 'rb')))
r = flat(plistlib.load(open(repo_p, 'rb')))
SENS = {'SystemSerialNumber', 'MLB', 'SystemUUID', 'ROM'}
rows, masked = [], 0
for k in sorted(set(u) | set(r)):
    a, b = u.get(k, '<缺>'), r.get(k, '<缺>')
    if a == b:
        continue
    if k.startswith('PlatformInfo.Generic.') and k.rsplit('.', 1)[-1] in SENS:
        masked += 1
        continue
    def f(v):
        if isinstance(v, bytes):
            try:
                s = v.decode('utf-8')
                if s.isprintable():
                    return repr(s)
            except UnicodeDecodeError:
                pass
            return v.hex()
        return repr(v)
    rows.append(f'{k}\n    U盘  : {f(a)}\n    母版 : {f(b)}')
with open(out_p, 'w') as fh:
    fh.write(f'# U盘 vs 仓库母版：{len(rows)} 处差异（三码等 {masked} 个字段已遮蔽）\n\n')
    fh.write('\n'.join(rows) if rows else '（除三码外无差异）\n')
print(f'  差异 {len(rows)} 处，三码遮蔽 {masked} 处')
for line in rows:
    print('  ' + line.replace('\n', '\n  '))
PY
else
  echo "  跳过: 找不到仓库 EFI/OC/config.plist"
fi

# ---- 4. 四个引导文件 ----
step 3 "引导文件"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
{
  echo "# 判断依据: 与仓库 RELEASE 母版比 sha256"
  for rel in EFI/OC/OpenCore.efi EFI/BOOT/BOOTx64.efi EFI/OC/Drivers/OpenRuntime.efi EFI/OC/Drivers/OpenCanopy.efi; do
    u="$MNT/$rel"
    [ -f "$u" ] || { printf '%-28s 缺失\n' "$(basename "$rel")"; continue; }
    uh="$(shasum -a 256 "$u" | cut -d' ' -f1)"
    us="$(stat -f%z "$u")"
    rh=""
    [ -f "$REPO/$rel" ] && rh="$(shasum -a 256 "$REPO/$rel" | cut -d' ' -f1)"
    if [ -n "$rh" ] && [ "$uh" = "$rh" ]; then tag="RELEASE(与仓库相同)"; else tag="非仓库版(应为 DEBUG)"; fi
    printf '%-28s %8s 字节  %s  %s\n' "$(basename "$rel")" "$us" "${uh:0:16}" "$tag"
  done
} > "$OUT/binaries.txt"
cat "$OUT/binaries.txt"

# ---- 5. 日志 ----
step 4 "OpenCore 日志"
N=0
for f in "$MNT"/opencore-*.txt; do
  [ -e "$f" ] || continue
  cp "$f" "$OUT/logs/" && N=$((N + 1))
done
if [ "$N" = 0 ]; then
  echo "  没有 opencore-*.txt —— 说明还没用这张 U 盘引导过（脚本输出不是日志）"
else
  echo "  已导出 $N 个，最新: $(ls -t "$OUT/logs" | head -1)"
fi

# ---- 6. 汇总 + 卸载 ----
{
  echo "设备 $ESP"
  echo "挂载点 $MNT"
  echo "日志数 $N"
  echo "空间 $(df -h "$MNT" | awk 'NR==2{print $4" 可用 / "$2}')"
} > "$OUT/summary.txt"

# sudo 创建的产物交给本人，避免之后读不了/删不掉
chown -R "$OWNER" "$OUT" 2>/dev/null || true
chmod -R u+rwX "$OUT" 2>/dev/null || true

if [ "$MNT" != "$WROOT/usb" ]; then
  echo
  echo "注意: 复用已有挂载点，不卸载"
else
  for i in 1 2 3; do
    if diskutil unmount "$ESP" >/dev/null 2>&1; then break; fi
    sleep 1
  done
  if diskutil info "$ESP" 2>/dev/null | grep -q "Mounted: *Yes"; then
    echo "警告: 卸载失败，挂载点保留: $MNT（未删除）"
  else
    rmdir "$MNT" 2>/dev/null || true
    rmdir "$WROOT" 2>/dev/null || true
  fi
fi

echo
echo "[5] 完成 → $OUT"
echo "    目录内容:"
ls -1 "$OUT"
