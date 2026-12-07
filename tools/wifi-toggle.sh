#!/bin/bash
# wifi-toggle.sh — 在 EFI/OC/config.plist 中切换内置无线（BCM4360）的启用状态
#
# 只改仓库侧，不碰分区、不碰三码。改完需自己同步 + 重启才生效。
#
# 用法:
#   ./tools/wifi-toggle.sh status        只读，显示当前四项状态
#   ./tools/wifi-toggle.sh off -n        预览「关闭无线」会改什么（不落盘）
#   ./tools/wifi-toggle.sh off           关闭无线
#   ./tools/wifi-toggle.sh on            恢复无线
#
# 关闭时同步调整的四类项:
#   1. Kernel/Add  四个无线 kext      → Enabled=false
#   2. Kernel/Block com.apple.iokit.IOSkywalkFamily → Enabled=false
#      （不注入旧版 Skywalk 就该让原生正常加载，否则网络栈少一层）
#   3. NVRAM boot-args                → 去掉 brcmfx-country=#a / revpatch=sbvmm
#   4. NVRAM csr-active-config        → 0x803 收回 0x0
#
# 实现说明: 全程用文本精确替换，不用 plistlib 回写
#   （plistlib 会丢格式与注释，实测 45715 字节 → 29126 字节、diff 2479 行）。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# WIFI_CFG 可指向副本做演练，不传则用仓库正式配置
CFG="${WIFI_CFG:-$REPO_ROOT/EFI/OC/config.plist}"

usage() {
  sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

ACTION=""
DRY=0
for a in "$@"; do
  case "$a" in
    status|off|on) ACTION="$a" ;;
    -n|--dry-run)  DRY=1 ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage; echo "未知参数: $a" >&2; exit 1 ;;
  esac
done
[ -n "$ACTION" ] || { usage; exit 1; }
[ -f "$CFG" ] || { echo "找不到 $CFG" >&2; exit 1; }
command -v python3 >/dev/null || { echo "需要 python3" >&2; exit 1; }

# ---------- status ----------
if [ "$ACTION" = "status" ]; then
  python3 - "$CFG" <<'PY'
import sys, plistlib
d = plistlib.load(open(sys.argv[1], 'rb'))
KEXTS = [
    'AirportBrcmFixup.kext',
    'IOSkywalkFamily.kext',
    'IO80211FamilyLegacy.kext',
    'IO80211FamilyLegacy.kext/Contents/PlugIns/AirPortBrcmNIC.kext',
]
add = {k['BundlePath']: bool(k.get('Enabled')) for k in d['Kernel']['Add']}
print("无线 kext:")
n_on = 0
for k in KEXTS:
    v = add.get(k)
    if v is None:
        print(f"  ??  {k}   (配置里没有)")
        continue
    n_on += 1 if v else 0
    print(f"  {'ON ' if v else 'off'} {k}")

blk = [b for b in d['Kernel'].get('Block', [])
       if b.get('Identifier') == 'com.apple.iokit.IOSkywalkFamily']
print("Kernel/Block (IOSkywalkFamily 屏蔽):",
      ('ON' if blk and blk[0].get('Enabled') else 'off'))

G = '7C436110-AB2A-4BBB-A880-FE41995C9F82'
n = d['NVRAM']['Add'].get(G, {})
print("boot-args:", repr(n.get('boot-args')))
csr = n.get('csr-active-config')
if isinstance(csr, bytes):
    print("csr-active-config: 0x%X" % int.from_bytes(csr, 'little'))
else:
    print("csr-active-config:", csr)

state = '开' if n_on == 4 and blk and blk[0].get('Enabled') else ('关' if n_on == 0 else '混合')
print(f"\n当前判定: 无线{state}（{n_on}/4 kext 启用）")
PY
  exit 0
fi

# ---------- 脏工作树提醒 ----------
if [ "$CFG" = "$REPO_ROOT/EFI/OC/config.plist" ] && ! git -C "$REPO_ROOT" diff --quiet -- EFI/OC/config.plist 2>/dev/null; then
  echo "⚠ EFI/OC/config.plist 有未提交改动，切换会叠加在其上，git diff 里会混在一起。"
  echo
fi

# ---------- off / on ----------
python3 - "$CFG" "$ACTION" "$DRY" <<'PY'
import sys, re, base64, difflib

cfg, action, dry = sys.argv[1], sys.argv[2], sys.argv[3] == '1'
want_on = (action == 'on')

KEXTS = [
    'AirportBrcmFixup.kext',
    'IOSkywalkFamily.kext',
    'IO80211FamilyLegacy.kext',
    'IO80211FamilyLegacy.kext/Contents/PlugIns/AirPortBrcmNIC.kext',
]
BLOCK_ID = 'com.apple.iokit.IOSkywalkFamily'
WIFI_ARGS = ['brcmfx-country=#a', 'revpatch=sbvmm']
CSR_ON, CSR_OFF = 0x803, 0x0

s = orig = open(cfg, encoding='utf-8').read()
notes = []


EN_RE = r'(<key>Enabled</key>\s*)<(true|false)\s*/>'


def set_bool(s, anchor_re, want, label, direction):
    """定位同一条目内的 Enabled 并设值。

    direction='after'  锚点（BundlePath）在 Enabled 之前 → 向后找
    direction='before' 锚点（Identifier）在 Enabled 之后 → 向前找
    两者都做跨 </dict> 检查，防止误改相邻条目。
    """
    m = re.search(anchor_re, s)
    if not m:
        notes.append(f"  !! 未找到锚点: {label}")
        return s
    new = 'true' if want else 'false'

    if direction == 'after':
        tail = s[m.end():]
        em = re.search(EN_RE, tail)
        if not em:
            notes.append(f"  !! 锚点后无 Enabled: {label}")
            return s
        if '</dict>' in tail[:em.start()]:
            notes.append(f"  !! 锚点与 Enabled 之间跨了 dict: {label}")
            return s
        a, b = m.end() + em.start(2), m.end() + em.end(2)
    else:
        head = s[:m.start()]
        em = None
        for mm in re.finditer(EN_RE, head):
            em = mm
        if em is None:
            notes.append(f"  !! 锚点前无 Enabled: {label}")
            return s
        if '</dict>' in head[em.end():]:
            notes.append(f"  !! Enabled 与锚点之间跨了 dict: {label}")
            return s
        a, b = em.start(2), em.end(2)

    old = s[a:b]
    if old == new:
        notes.append(f"  =  {label}: 已是 {new}")
        return s
    notes.append(f"  ~  {label}: {old} -> {new}")
    return s[:a] + new + s[b:]


for k in KEXTS:
    s = set_bool(
        s,
        r'<key>BundlePath</key>\s*<string>' + re.escape(k) + r'</string>',
        want_on, f'kext {k}', 'after')

s = set_bool(
    s,
    r'<key>Identifier</key>\s*<string>' + re.escape(BLOCK_ID) + r'</string>',
    want_on, f'Block {BLOCK_ID}', 'before')

# boot-args
m = re.search(r'(<key>boot-args</key>\s*<string>)([^<]*)(</string>)', s)
if not m:
    notes.append("  !! 未找到 boot-args")
else:
    old = m.group(2)
    args = old.split()
    if want_on:
        for a in WIFI_ARGS:
            if a not in args:
                args.append(a)
    else:
        args = [a for a in args if a not in WIFI_ARGS]
    new = ' '.join(args)
    if new != old:
        notes.append(f"  ~  boot-args: {old!r} -> {new!r}")
        s = s[:m.start(2)] + new + s[m.end(2):]
    else:
        notes.append(f"  =  boot-args: 已是 {new!r}")

# csr-active-config
m = re.search(r'(<key>csr-active-config</key>\s*<data>)([A-Za-z0-9+/=]*)(</data>)', s)
target = CSR_ON if want_on else CSR_OFF
if not m:
    notes.append("  !! 未找到 csr-active-config")
else:
    try:
        cur = int.from_bytes(base64.b64decode(m.group(2)), 'little')
    except Exception:
        cur = None
    if cur == target:
        notes.append(f"  =  csr-active-config: 已是 0x{target:X}")
    else:
        newb64 = base64.b64encode(target.to_bytes(4, 'little')).decode()
        notes.append(f"  ~  csr-active-config: "
                     f"{'0x%X' % cur if cur is not None else '?'} -> 0x{target:X}")
        s = s[:m.start(2)] + newb64 + s[m.end(2):]

print('\n'.join(notes))

if s == orig:
    print("\n状态未变化，无需改动。")
    sys.exit(0)

if dry:
    print("\n--- 预览 diff（未落盘）---")
    for line in difflib.unified_diff(
            orig.splitlines(), s.splitlines(),
            'config.plist 当前', 'config.plist 切换后', lineterm='', n=2):
        print(line)
    sys.exit(0)

with open(cfg, 'w', encoding='utf-8') as f:
    f.write(s)
print(f"\n已写入 {cfg}")
PY

if [ "$DRY" = "1" ]; then
  echo
  echo "（预览模式，未修改任何文件、未同步分区）"
  exit 0
fi

echo
echo "=== 校验 ==="
plutil -lint "$CFG"
if [ "$CFG" = "$REPO_ROOT/EFI/OC/config.plist" ]; then
  echo
  echo "=== git diff ==="
  git -C "$REPO_ROOT" --no-pager diff --stat -- EFI/OC/config.plist
fi
echo
echo "下一步（需你自己执行，脚本不代劳）："
if [ "$ACTION" = "off" ]; then
  echo "  ./tools/sync-to-efi.sh config     # 写入分区（写前自动备份、自动保护三码）"
  echo "  重启后无线停止工作；蓝牙、有线、AirDrop 之外的网络不受影响"
else
  echo "  ./tools/sync-to-efi.sh config     # 写入分区"
  echo "  重启后无线恢复"
fi
