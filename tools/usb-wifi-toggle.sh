#!/bin/bash
# usb-wifi-toggle.sh —— 优盘应急盘「无线开 / 关」切换（与 tools/wifi-toggle.sh 对称）
#
# 与 wifi-toggle.sh 的区别：
#   wifi-toggle.sh 只翻转 Enabled —— 生产盘 4 条 Add + 1 条 Block 一直都在，只是 false。
#   本脚本要处理「条目不存在」的情况 —— 优盘 2026-12-09 改造时把 3 个 kext 目录、
#   3 条 Add、1 条 Block 全删了（用户选「删文件+删条目」），所以 on 时得把条目插回去、
#   把目录从仓库拷过去。
#
# 用法：
#   ./tools/usb-wifi-toggle.sh status          查看当前形态
#   ./tools/usb-wifi-toggle.sh on   [-n]       恢复无线（拷 3 目录 + 4 条 Add + 1 条 Block + csr 0x803）
#   ./tools/usb-wifi-toggle.sh off  [-n]       彻底删除（回 add 13 条 / block 空 / csr 0x0）
#   -n 只预览不写入
#
# 环境变量：
#   USB_EFI    优盘 ESP 挂载点（默认 /Volumes/EFI-USB/EFI）
#   USB_CFG    直接指定 config 路径（测试用，会跳过挂载检查）
#   USB_KEXTS  直接指定 Kexts 目录（测试用）
#   REPO_EFI   仓库 EFI 路径（默认脚本上一级/EFI，作为 kext 与条目模板的来源）
#
# 缩进自适应：优盘是 Tab，仓库是 4 空格，脚本按现有条目的缩进推导，不写死。
#
# 安全：只动 Kernel/Add、Kernel/Block、NVRAM 的 boot-args 与 csr-active-config。
#       绝不触碰 PlatformInfo/Generic 的三码（优盘那套是在用真身份）。

set -u

MODE=""
DRY=0
for a in "$@"; do
  case "$a" in
    -n|--dry-run) DRY=1 ;;
    status|on|off) MODE="$a" ;;
    -h|--help)
      sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "未知参数: $a（用 -h 看用法）" >&2; exit 2 ;;
  esac
done
[ -z "$MODE" ] && { echo "缺动作：status | on | off（-h 看用法）" >&2; exit 2; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_EFI="${REPO_EFI:-$REPO_ROOT/EFI}"
USB_EFI="${USB_EFI:-/Volumes/EFI-USB/EFI}"
CFG="${USB_CFG:-$USB_EFI/OC/config.plist}"
KEXTS="${USB_KEXTS:-$USB_EFI/OC/Kexts}"

[ -f "$CFG" ] || { echo "✗ 找不到 config: $CFG" >&2; echo "  优盘没挂载？先 diskutil list 看，或 USB_CFG= 指定副本" >&2; exit 1; }
[ -f "$REPO_EFI/OC/config.plist" ] || { echo "✗ 找不到仓库 config: $REPO_EFI/OC/config.plist" >&2; exit 1; }

/usr/bin/python3 - "$CFG" "$MODE" "$DRY" "$REPO_EFI" "$KEXTS" <<'PY'
import sys, os, re, base64, plistlib, shutil, subprocess

CFG, MODE, DRY, REPO, KEXTS = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4], sys.argv[5]
REPO_CFG = os.path.join(REPO, "OC/config.plist")
REPO_KEXTS = os.path.join(REPO, "OC/Kexts")

WIFI_ADD = [
    "AirportBrcmFixup.kext",
    "IOSkywalkFamily.kext",
    "IO80211FamilyLegacy.kext",
    "IO80211FamilyLegacy.kext/Contents/PlugIns/AirPortBrcmNIC.kext",
]
# 磁盘上的目录（AirPortBrcmNIC 在 IO80211FamilyLegacy 里，不单列）
WIFI_DIRS = ["AirportBrcmFixup.kext", "IOSkywalkFamily.kext", "IO80211FamilyLegacy.kext"]
BLOCK_ID = "com.apple.iokit.IOSkywalkFamily"
GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
WIFI_ARGS = ["brcmfx-country=#a", "revpatch=sbvmm"]
CSR_ON, CSR_OFF = b"\x03\x08\x00\x00", b"\x00\x00\x00\x00"


def die(msg):
    print(f"✗ {msg}", file=sys.stderr)
    sys.exit(1)


def esc(s):
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def ind_of(line):
    return line[:len(line) - len(line.lstrip())]


def find_key(lines, key, start=0):
    suf = f"<key>{key}</key>"
    for i in range(start, len(lines)):
        if lines[i].strip() == suf:
            return i
    return None


# ---------- 序列化 dict → 文本行（缩进由 base/unit 决定） ----------
def val_lines(v, base, unit):
    if isinstance(v, bool):
        return [f'{base}<{"true" if v else "false"}/>']
    if isinstance(v, int):
        return [f'{base}<integer>{v}</integer>']
    if isinstance(v, str):
        return [f'{base}<string>{esc(v)}</string>']
    if isinstance(v, bytes):
        b64 = base64.b64encode(v).decode()
        return [f'{base}<data>', f'{base}{b64}', f'{base}</data>']
    if isinstance(v, list):
        if not v:
            return [f'{base}<array/>']
        out = [f'{base}<array>']
        for x in v:
            out += val_lines(x, base + unit, unit)
        return out + [f'{base}</array>']
    if isinstance(v, dict):
        out = [f'{base}<dict>']
        for k, x in v.items():
            out.append(f'{base}{unit}<key>{esc(k)}</key>')
            out += val_lines(x, base + unit, unit)
        return out + [f'{base}</dict>']
    raise TypeError(f"不支持的类型 {type(v)}")


# ---------- Kernel/Add 的数组范围 ----------
def add_span(lines):
    """返回 (open_idx, close_idx, base)：base = '<key>Add</key>' 的缩进"""
    ki = find_key(lines, "Kernel")
    if ki is None:
        die("config 里找不到 Kernel 段")
    ai = find_key(lines, "Add", ki)
    if ai is None:
        die("Kernel 段里找不到 Add")
    base = ind_of(lines[ai])
    a = ai + 1
    if lines[a].strip() == "<array/>":
        return a, a, base
    if lines[a].strip() != "<array>":
        die(f"Add 后面不是 <array>：{lines[a]!r}")
    ci = next((i for i in range(a + 1, len(lines)) if lines[i].strip() == "</array>"), None)
    if ci is None:
        die("Add 的 </array> 没找到")
    return a, ci, base


def entries(lines, open_i, close_i):
    """返回 [(begin, end, BundlePath)]；Add 条目内无嵌套 dict，可直接配对"""
    out, i = [], open_i + 1
    while i < close_i:
        if lines[i].strip() == "<dict>":
            j = i
            while j < close_i and lines[j].strip() != "</dict>":
                j += 1
            bp = None
            for k in range(i, j):
                if lines[k].strip() == "<key>BundlePath</key>":
                    v = lines[k + 1].strip()
                    bp = v[len("<string>"):-len("</string>")]
                    break
            out.append((i, j, bp))
            i = j + 1
        else:
            i += 1
    return out


def find_entry(es, bp):
    return next((e for e in es if e[2] == bp), None)


def block_close(lines, bi):
    ci = next((i for i in range(bi + 2, len(lines)) if lines[i].strip() == "</array>"), None)
    if ci is None:
        die("Block 的 </array> 没找到")
    return ci


def block_dict_span(lines, bi):
    """返回 Block 里 IOSkywalkFamily 那个 dict 的 (begin, end)，找不到返回 None"""
    ci = block_close(lines, bi)
    idl = [i for i in range(bi + 2, ci)
           if BLOCK_ID in lines[i] and lines[i].strip().startswith("<string>")]
    if not idl:
        return None
    s = max(i for i in range(bi + 2, idl[0]) if lines[i].strip() == "<dict>")
    e = min(i for i in range(idl[0], ci) if lines[i].strip() == "</dict>")
    return s, e


def set_enabled(lines, ent, on):
    b, e, _ = ent
    for k in range(b, e):
        if lines[k].strip() == "<key>Enabled</key>":
            ind = ind_of(lines[k + 1])
            lines[k + 1] = ind + ("<true/>" if on else "<false/>")
            return True
    return False


# ---------- 读状态 ----------
d = plistlib.load(open(CFG, "rb"))
nv = d["NVRAM"]["Add"].get(GUID, {})
bootargs = nv.get("boot-args", "")
if isinstance(bootargs, bytes):
    bootargs = bootargs.decode()
csr = nv.get("csr-active-config", b"")
blocks = d["Kernel"]["Block"]
adds = {e["BundlePath"]: e["Enabled"] for e in d["Kernel"]["Add"]}
present = [bp for bp in WIFI_ADD if bp in adds]
enabled = [bp for bp in WIFI_ADD if adds.get(bp)]


def show_status():
    print("优盘无线形态")
    print(f"  config : {CFG}")
    print(f"  Kexts  : {KEXTS}")
    print()
    for bp in WIFI_ADD:
        if bp not in adds:
            print(f"  ◦ {bp:<62} 条目缺失")
        else:
            print(f"  {'●' if adds[bp] else '○'} {bp:<62} Enabled={str(adds[bp]).lower()}")
    b = next((x for x in blocks if x.get("Identifier") == BLOCK_ID), None)
    print(f"  {'●' if b and b['Enabled'] else ('○' if b else '◦')} Block {BLOCK_ID:<55} "
          + ("条目缺失" if not b else f"Enabled={str(b['Enabled']).lower()}"))
    print()
    if csr:
        print(f"  csr-active-config = 0x{int.from_bytes(csr, 'little'):X}（{csr.hex()}）")
    else:
        print("  csr-active-config = 未设置")
    print(f"  boot-args         = {bootargs or '（空）'}")
    print()
    if len(enabled) == 4 and b and b["Enabled"]:
        print("  判定：无线【开】")
    elif not present and not b:
        print("  判定：无线【关·彻底删除形态】")
    elif present and not enabled and b is not None and not b["Enabled"]:
        print("  判定：无线【关·条目留档形态】（同生产盘）")
    else:
        print("  判定：混合状态（建议跑 on 或 off 归一）")


if MODE == "status":
    show_status()
    sys.exit(0)

want_on = (MODE == "on")
if (any(a in bootargs.split() for a in WIFI_ARGS) == want_on
        and [bp for bp in WIFI_ADD if bp in adds and adds[bp]] == (WIFI_ADD if want_on else [])
        and (any(x.get("Identifier") == BLOCK_ID and x["Enabled"] for x in blocks) == want_on)):
    print(f"已经是「无线{'开' if want_on else '关'}」形态，无需改动。")
    show_status()
    sys.exit(0)

# ---------- kext 目录 ----------
kex_ops = []
if want_on:
    for dname in WIFI_DIRS:
        src, dst = os.path.join(REPO_KEXTS, dname), os.path.join(KEXTS, dname)
        if os.path.isdir(dst):
            kex_ops.append(f"  已存在 {dname}")
        elif not os.path.isdir(src):
            die(f"仓库里找不到 {dname}，无法拷入优盘")
        else:
            kex_ops.append(f"  拷入 {dname}  ← 仓库")
else:
    for dname in WIFI_DIRS:
        dst = os.path.join(KEXTS, dname)
        kex_ops.append(f"  删除 {dname}" if os.path.isdir(dst) else f"  已无 {dname}")

# ---------- 改 config（内存里完成） ----------
lines = open(CFG, encoding="utf-8").read().split("\n")
o, c, BASE = add_span(lines)
es0 = entries(lines, o, c)
UNIT = (ind_of(lines[es0[0][0]])[len(BASE):] if es0 else "\t") or "\t"
ENTRY = BASE + UNIT
log = []

if want_on:
    # 数据源：仓库 config 里的原条目（保证字段完整）
    rd = plistlib.load(open(REPO_CFG, "rb"))
    tpl = {e["BundlePath"]: e for e in rd["Kernel"]["Add"]}
    tpl_block = next((x for x in rd["Kernel"]["Block"] if x.get("Identifier") == BLOCK_ID), None)
    if tpl_block is None:
        die("仓库 config 里没有 IOSkywalkFamily 的 Block 条目，无法作模板")

    for bp in WIFI_ADD:
        o, c, BASE = add_span(lines)
        ent = find_entry(entries(lines, o, c), bp)
        if ent:
            if set_enabled(lines, ent, True):
                log.append(f"  Add {bp}: Enabled=true")
        else:
            if bp not in tpl:
                die(f"仓库 config 里没有 {bp} 的条目，无法作模板")
            item = dict(tpl[bp])
            item["Enabled"] = True      # 仓库模板是无线关形态（false），插入时必须置真
            new = val_lines(item, ENTRY, UNIT)
            if bp == "AirportBrcmFixup.kext":
                # 与仓库顺序一致：插在 AppleALC 之前
                anchor = find_entry(entries(lines, o, c), "AppleALC.kext")
                if anchor:
                    pos = anchor[0]
                else:
                    allent = entries(lines, o, c)
                    pos = (allent[-1][1] + 1) if allent else o + 1
            else:
                pos = c                    # 其余 3 条追加到末尾
            lines[pos:pos] = new
            log.append(f"  Add {bp}: 插入条目（{len(new)} 行）")

    # Block（在 Add 的 </array> 之后）
    o, c, BASE = add_span(lines)
    bi = find_key(lines, "Block", c)
    if bi is None:
        die("找不到 Kernel/Block")
    if lines[bi + 1].strip() == "<array/>":
        blk = dict(tpl_block)
        blk["Enabled"] = True          # 同理：模板是 false，恢复时要 true
        lines[bi + 1:bi + 2] = [BASE + "<array>"] + val_lines(blk, ENTRY, UNIT) + [BASE + "</array>"]
        log.append("  Block IOSkywalkFamily: 插入条目（原为空数组）")
    else:
        sp = block_dict_span(lines, bi)
        if sp and set_enabled(lines, (sp[0], sp[1], BLOCK_ID), True):
            log.append("  Block IOSkywalkFamily: Enabled=true（条目已在）")
        else:
            log.append("  Block IOSkywalkFamily: 已存在且已启用，未动")

else:  # off
    # Add：从后往前删，避免索引位移
    while True:
        o, c, BASE = add_span(lines)
        hit = [e for e in entries(lines, o, c) if e[2] in WIFI_ADD]
        if not hit:
            break
        for b, e, bp in sorted(hit, key=lambda x: -x[0]):
            del lines[b:e + 1]
            log.append(f"  Add {bp}: 删除条目（{e - b + 1} 行）")

    # Block
    o, c, BASE = add_span(lines)
    bi = find_key(lines, "Block", c)
    if bi is None:
        die("找不到 Kernel/Block")
    if lines[bi + 1].strip() == "<array/>":
        log.append("  Block: 本来就是空，跳过")
    else:
        ci = next(i for i in range(bi + 2, len(lines)) if lines[i].strip() == "</array>")
        body = lines[bi + 2:ci]
        idlines = [i for i in range(len(body))
                   if BLOCK_ID in body[i] and body[i].strip().startswith("<string>")]
        if not idlines:
            log.append("  Block: 无 IOSkywalkFamily 条目，跳过")
        else:
            s = max(i for i in range(idlines[0]) if body[i].strip() == "<dict>")
            e = min(i for i in range(idlines[0], len(body)) if body[i].strip() == "</dict>")
            del body[s:e + 1]
            lines[bi + 2:ci] = body
            log.append(f"  Block IOSkywalkFamily: 删除条目（{e - s + 1} 行）")
            if lines[bi + 1].strip() == "<array>" and lines[bi + 2].strip() == "</array>":
                lines[bi + 1:bi + 3] = [BASE + "<array/>"]
                log.append("  Block: 已空 → 退回 <array/>")

# ---------- NVRAM：boot-args ----------
joined = "\n".join(lines)
pat_ba = re.compile(r'(<key>boot-args</key>\s*)(<string>.*?</string>|<data>\s*[^<]*?\s*</data>)', re.S)
m = pat_ba.search(joined)
if not m:
    die("找不到 boot-args")
cur = m.group(2)
if cur.lstrip().startswith("<string>"):
    txt = re.sub(r"^<string>(.*)</string>$", r"\1", cur, flags=re.S)
else:
    txt = base64.b64decode("".join(re.sub(r"</?data>", "", cur).split())).decode()
toks = txt.split()
if want_on:
    for a in WIFI_ARGS:
        if a not in toks:
            toks.append(a)
else:
    toks = [t for t in toks if t not in WIFI_ARGS]
new_ba = " ".join(toks)
if new_ba != txt:
    ind = ind_of(joined[joined.rfind("\n", 0, m.start()) + 1:m.start()])
    joined = joined[:m.start()] + m.group(1) + f"<string>{new_ba}</string>" + joined[m.end():]
    log.append(f"  boot-args: {txt!r} → {new_ba!r}")

# ---------- NVRAM：csr-active-config ----------
pat_csr = re.compile(r'(<key>csr-active-config</key>\s*)(<data>\s*[^<]*?\s*</data>|<string>[^<]*</string>)', re.S)
m2 = pat_csr.search(joined)
if not m2:
    die("找不到 csr-active-config")
target = CSR_ON if want_on else CSR_OFF
cur_b = base64.b64decode("".join(re.sub(r"</?(data|string)>", "", m2.group(2)).split()))
if cur_b != target:
    ind = ind_of(joined[joined.rfind("\n", 0, m2.start()) + 1:m2.start()])
    b64 = base64.b64encode(target).decode()
    joined = joined[:m2.start()] + m2.group(1) + f"<data>\n{ind}{b64}\n{ind}</data>" + joined[m2.end():]
    log.append(f"  csr-active-config: {cur_b.hex()} → {target.hex()}")

lines = joined.split("\n")

# ---------- 落盘 ----------
print(f"{'[dry-run] ' if DRY else ''}动作: {'恢复无线' if want_on else '彻底关闭无线'}")
print("\n".join(log) if log else "  无 config 变更")
print("\nkext 目录:")
print("\n".join(kex_ops))

if DRY:
    print("\n[dry-run] 未写入任何内容")
    sys.exit(0)

open(CFG, "w", encoding="utf-8").write("\n".join(lines))
print(f"\n已写入 {CFG}")

if want_on:
    for dname in WIFI_DIRS:
        src, dst = os.path.join(REPO_KEXTS, dname), os.path.join(KEXTS, dname)
        if not os.path.isdir(dst):
            shutil.copytree(src, dst)
            print(f"  已拷入 {dname}")
else:
    for dname in WIFI_DIRS:
        dst = os.path.join(KEXTS, dname)
        if os.path.isdir(dst):
            shutil.rmtree(dst)
            print(f"  已删除 {dname}")

print("\n最终校验")
try:
    plistlib.load(open(CFG, "rb"))
    print("  plist 语法 OK ✓")
except Exception as ex:
    die(f"plist 语法坏了：{ex}")

d2 = plistlib.load(open(CFG, "rb"))
if d2["PlatformInfo"]["Generic"] != d["PlatformInfo"]["Generic"]:
    die("⚠ PlatformInfo 被改动了，请立刻从备份恢复！")
print("  三码未变 ✓")

ocv = os.path.expanduser("~/oc-tools/108-release/Utilities/ocvalidate/ocvalidate")
if os.path.exists(ocv):
    r = subprocess.run([ocv, CFG], capture_output=True, text=True)
    out = [l for l in (r.stdout or "").splitlines() if l.strip()]
    print(f"  ocvalidate: {out[-1] if out else '(无输出)'}")
PY

echo
echo "（改了优盘 config，需重新从优盘启动才生效）"
