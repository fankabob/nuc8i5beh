#!/bin/zsh
# compare-efi.sh — 三处 EFI 一致性比对（git 仓库 / 内置盘 ESP / U 盘 ESP）
#
# 用法:
#   sudo ./tools/compare-efi.sh                  # 自动识别内置盘与 U 盘的 ESP
#   ./tools/compare-efi.sh DIR_A DIR_B DIR_C     # 直接比对三个目录（不需要 root）
#
# 盘号不写死：插拔/重启后 disk 编号会变（同一天里 U 盘从 disk6s1 变成 disk2s1，
# 而 disk6s1 后来变成了系统挂载的 PKITrustStore 磁盘映像）。未指定时按
# 「internal / external 物理盘上的 EFI 分区」自动识别，并校验里面真有
# EFI/OC/config.plist，避免认错卷又报“没有 EFI 目录”。
# 手动指定: INTERNAL_DEV=disk0s1 USB_DEV=disk2s1 sudo -E ./tools/compare-efi.sh
#
# 判定口径:
#   - 普通文件: 按 sha256 逐字节比较，不比时间戳 / 权限 / 所有权
#   - OC/config.plist: 先把四个 SMBIOS 字段归一（见下），再比语义哈希。
#     三码在仓库与实机之间本来就不同（仓库是公开占位值，实机是正在用的身份），
#     直接比字节会把这条预期差异一直报出来，掩盖真正的问题。
#     U 盘侧另有一组“安装盘专用”开关，按设计允许不同，比对时同样归一:
#       Misc.Boot.ShowPicker / Timeout / HideAuxiliary / PickerMode
#       Misc.Debug.* 六个调试开关
#       Kernel.Quirks.PanicNoKextDump / Booter.Quirks.EnableWriteUnprotector
#       Kernel.Block[IOSkywalkFamily].Enabled / NVRAM boot-args
#       四个引导文件（OC/OpenCore.efi、BOOT/BOOTx64.efi、
#       OC/Drivers/OpenRuntime.efi、OC/Drivers/OpenCanopy.efi）
#                                         U 盘可换 DEBUG 构建，哈希归一
#     内置盘不享受这些豁免：仓库与内置盘必须逐字节一致。
#   - 四个三码单独出一张对照表，用来确认 U 盘是否带了真机身份
#   - tools/esp-lite.txt 列出的路径（readme、备用 config、无对应硬件的 kext）
#     只在仓库留档，不计入比对；其中 Kernel.Add 条目仅当 Enabled=false 才豁免，
#     一旦被启用就会立刻报差异，避免「启用了却不存在」被藏起来
#   - 忽略 FAT32 上由 macOS 自动生成的元数据:
#       ._* / .DS_Store / .Spotlight-V100 / .fseventsd / .Trashes
#
# 退出码: 0 一致；1 存在差异；2 环境错误

set -euo pipefail

REPO_DIR="${0:A:h:h}"
DEFAULT_REPO="$REPO_DIR/EFI"
INTERNAL_DEV="${INTERNAL_DEV-}"
USB_DEV="${USB_DEV-}"
SMB_KEYS=(SystemSerialNumber MLB SystemUUID ROM)

# ---- 精简清单：只在仓库留档、不进 ESP 的路径（见 tools/esp-lite.txt）----
# 这些路径不参与比对，否则每次都会把「仓库有、分区没有」报成异常。
# 但只豁免「不存在」：分区上多出来的别的东西照样会报。
LITE_FILE="$REPO_DIR/tools/esp-lite.txt"
LITE_EXACTS=()
LITE_PREFIXES=()
typeset -A LITE_N
LITE_N=()

load_lite() {
  [[ -f "$LITE_FILE" ]] || return 0
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${${line##[[:space:]]#}%%[[:space:]]#}"
    [[ -z "$line" ]] && continue
    case "$line" in
      *'*') LITE_PREFIXES+=("${line%\*}") ;;
      *)    LITE_EXACTS+=("$line") ;;
    esac
  done < "$LITE_FILE"
}

# $1 = 相对 EFI/ 的路径
lite_match() {
  local p="$1" x
  for x in "${LITE_EXACTS[@]}"; do
    [[ "$p" == "$x" ]] && return 0
  done
  for x in "${LITE_PREFIXES[@]}"; do
    [[ "$p" == "$x"* ]] && return 0
  done
  return 1
}

die()  { print -u2 "错误: $*"; exit 2 }
MOUNT_DEVS=()
WORK=""

# 卸载重试：mdsync / Spotlight 会短暂占用 ESP，unmount 可能被拒。
unmount_retry() {
  local dev="$1" i mp=""
  for i in 1 2 3 4 5; do
    mp=$(diskutil info -plist "$dev" 2>/dev/null | plutil -extract MountPoint raw -o - - 2>/dev/null || true)
    [[ -z "$mp" ]] && return 0
    diskutil unmount "$dev" >/dev/null 2>&1 || true
    sleep 1
  done
  mp=$(diskutil info -plist "$dev" 2>/dev/null | plutil -extract MountPoint raw -o - - 2>/dev/null || true)
  [[ -z "$mp" ]]
}

# 安全清理：设备没真正卸载前绝不 rm -rf 工作目录 ——
# rm 不认挂载边界，会递归进挂在里面的 ESP 把内容删空（2026-11-30 已出过一次事故）。
cleanup() {
  local dev ok=1
  for dev in $MOUNT_DEVS; do unmount_retry "$dev" || ok=0; done
  if (( ok == 0 )); then
    print -u2 "警告: ESP 仍在挂载，保留 ${WORK}（未删除任何内容）"
    return 0
  fi
  [[ -n "$WORK" ]] && rm -rf "$WORK" 2>/dev/null
  return 0
}
trap cleanup EXIT

# 挂载一个 ESP，把实际挂载点写进 REPLY。
# 已经挂着的直接复用：此时 diskutil mount -mountPoint 会返回成功但忽略目标目录，
# 造成临时目录空、后续误判"没有 EFI 目录"。
mount_esp() {
  local dev="$1" want="$2" mp=""
  mp=$(diskutil info -plist "$dev" 2>/dev/null | plutil -extract MountPoint raw -o - - 2>/dev/null || true)
  # 挂在临时目录下的先卸掉重挂：临时目录一旦被清理，挂载点就成了悬空路径
  if [[ -n "$mp" && -d "$mp" ]]; then
    case "$mp" in
      /tmp/*|/private/tmp/*)
        diskutil unmount "$mp" >/dev/null 2>&1 || true
        mp=$(diskutil info -plist "$dev" 2>/dev/null | plutil -extract MountPoint raw -o - - 2>/dev/null || true)
        if [[ -n "$mp" && -d "$mp" ]]; then
          print -u2 "  ${dev} 仍挂载于 ${mp}（未能卸载），复用"
          REPLY="$mp"
          return 0
        fi
        ;;
      *)
        print -u2 "  ${dev} 已挂载于 ${mp}，复用"
        REPLY="$mp"
        return 0
        ;;
    esac
  fi
  mkdir -p "$want"
  diskutil mount -mountPoint "$want" "$dev" >/dev/null 2>&1 || return 1
  mp=$(diskutil info -plist "$dev" 2>/dev/null | plutil -extract MountPoint raw -o - - 2>/dev/null || true)
  [[ -n "$mp" && -d "$mp" ]] || return 1
  MOUNT_DEVS+=("$dev")
  REPLY="$mp"
}

# 自动识别 ESP：$1 = internal | external，取该物理盘上 TYPE/NAME 都是 EFI 的分区。
# 只在没有显式指定设备时用；识别失败由调用方报错并提示手动指定。
detect_esp() {
  local scope="$1" d cand
  for d in $(diskutil list | awk -v s="($scope, physical)" 'index($0, s) {gsub("/dev/", "", $1); print $1}'); do
    cand=$(diskutil list "/dev/$d" 2>/dev/null | awk '$2 == "EFI" && $3 == "EFI" {print $NF; exit}')
    if [[ -n "$cand" ]]; then print -r -- "$cand"; return 0; fi
  done
  return 1
}

# ---- 1. 确定要比的三个位置 ----
load_lite
if [[ $# -eq 3 && -d "$1" && -d "$2" && -d "$3" ]]; then
  A="$1"; B="$2"; C="$3"
  WORK=$(mktemp -d /tmp/efi-cmp.XXXXXX)
else
  [[ $# -eq 0 ]] || { print -u2 "用法: ${0:t} [DIR_A DIR_B DIR_C]"; exit 2; }
  [[ $EUID -eq 0 ]] || die "挂载 ESP 需要 root：sudo ${0:t}"

  A="$DEFAULT_REPO"
  [[ -d "$A" ]] || die "找不到仓库 EFI: $A"

  WORK=$(mktemp -d /tmp/efi-cmp.XXXXXX)
  mkdir -p "$WORK/int" "$WORK/usb"

  print "挂载分区…"
  if [[ -z "$INTERNAL_DEV" ]]; then
    INTERNAL_DEV=$(detect_esp internal) || die "找不到内置盘的 EFI 分区，请指定: INTERNAL_DEV=diskXs1 sudo -E ${0:t}"
    print "  内置盘 ESP: ${INTERNAL_DEV}"
  fi
  if [[ -z "$USB_DEV" ]]; then
    USB_DEV=$(detect_esp external) || die "找不到外接盘（U 盘）的 EFI 分区，插好 U 盘或指定: USB_DEV=diskXs1 sudo -E ${0:t}"
    print "  U 盘 ESP: ${USB_DEV}"
  fi

  mount_esp "$INTERNAL_DEV" "$WORK/int" || die "挂载 $INTERNAL_DEV 失败"
  INT_MNT="$REPLY"
  mount_esp "$USB_DEV" "$WORK/usb" || die "挂载 $USB_DEV 失败"
  USB_MNT="$REPLY"

  B="$INT_MNT/EFI"
  C="$USB_MNT/EFI"

  # 认错卷（例如 disk6s1 其实是 PKITrustStore 磁盘映像）在这里拦下，别等报“没有 EFI 目录”
  [[ -f "$B/OC/config.plist" ]] || die "${INTERNAL_DEV}（${INT_MNT}）不是 EFI 系统分区：没有 EFI/OC/config.plist"
  [[ -f "$C/OC/config.plist" ]] || die "${USB_DEV}（${USB_MNT}）不是 EFI 系统分区：没有 EFI/OC/config.plist"
fi

# ---- 2. config.plist 归一（三码 + U 盘专用开关） ----
# mode=usb 时，把 U 盘的“安装盘专用”键对齐到仓库母版的值，而不是写死的 0。
# 这样 U 盘开调试不报差异，内置盘若被误改仍然能报出来。
norm_config() {
  local src="$1" dst="$2" mode="${3:-none}" base="${4:-}"
  # 精简清单里的 kext 目录前缀（用 | 连接），供 python 侧剔除对应的禁用条目
  local lite_pre="" x
  for x in "${LITE_PREFIXES[@]}"; do lite_pre="${lite_pre}${x}|"; done
  python3 - "$src" "$dst" "$mode" "$base" "$lite_pre" <<'PY'
import sys, plistlib
src, dst, mode, base_cfg = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
lite_pre = sys.argv[5] if len(sys.argv) > 5 else ''
GUID = '7C436110-AB2A-4BBB-A880-FE41995C9F82'
with open(src, 'rb') as f:
    d = plistlib.load(f)

# 精简清单内的 Kernel.Add 条目：仅当 Enabled=false 时剔除（两侧都不计）。
# 哪天有人把它启用了，这里就不剔，比对会立刻报差异。
_lite = [x for x in lite_pre.split('|') if x]
_add = d.get('Kernel', {}).get('Add')
if _lite and isinstance(_add, list):
    _kept = []
    for _e in _add:
        _rel = 'OC/Kexts/' + str(_e.get('BundlePath', '')) + '/'
        if any(_rel.startswith(_p) for _p in _lite) and not _e.get('Enabled'):
            continue
        _kept.append(_e)
    if len(_kept) != len(_add):
        d['Kernel']['Add'] = _kept
g = d.setdefault('PlatformInfo', {}).setdefault('Generic', {})
for k in ('SystemSerialNumber', 'MLB', 'SystemUUID'):
    if k in g:
        g[k] = 'PLACEHOLDER'
if 'ROM' in g:
    g['ROM'] = b'\x00' * 6
if mode == 'usb':
    base = {}
    if base_cfg:
        try:
            with open(base_cfg, 'rb') as f:
                base = plistlib.load(f)
        except Exception:
            base = {}

    misc = d.setdefault('Misc', {})
    bmisc = base.get('Misc', {})
    for k in ('ShowPicker', 'Timeout', 'HideAuxiliary', 'PickerMode'):
        if k in bmisc.get('Boot', {}):
            misc.setdefault('Boot', {})[k] = bmisc['Boot'][k]
    for k in ('AppleDebug', 'ApplePanic', 'DisableWatchDog',
              'DisplayDelay', 'DisplayLevel', 'Target'):
        if k in bmisc.get('Debug', {}):
            misc.setdefault('Debug', {})[k] = bmisc['Debug'][k]

    ker = d.setdefault('Kernel', {})
    bker = base.get('Kernel', {})
    if 'PanicNoKextDump' in bker.get('Quirks', {}):
        ker.setdefault('Quirks', {})['PanicNoKextDump'] = bker['Quirks']['PanicNoKextDump']
    bmap = {x.get('Identifier'): x.get('Enabled') for x in bker.get('Block', [])}
    for e in ker.get('Block', []):
        i = e.get('Identifier')
        if i in bmap:
            e['Enabled'] = bmap[i]

    boot = d.setdefault('Booter', {})
    bboot = base.get('Booter', {})
    if 'EnableWriteUnprotector' in bboot.get('Quirks', {}):
        boot.setdefault('Quirks', {})['EnableWriteUnprotector'] = bboot['Quirks']['EnableWriteUnprotector']

    nv = d.setdefault('NVRAM', {}).setdefault('Add', {})
    bnv = base.get('NVRAM', {}).get('Add', {})
    if 'boot-args' in bnv.get(GUID, {}):
        nv.setdefault(GUID, {})['boot-args'] = bnv[GUID]['boot-args']
with open(dst, 'wb') as f:
    plistlib.dump(d, f, fmt=plistlib.FMT_XML, sort_keys=True)
PY
}

# ---- 3. 生成清单（路径 + sha256） ----
build_manifest() {
  local root="$1" out="$2" mode="${3:-none}" base="${4:-}"
  if [[ ! -d "$root" ]]; then
    : > "$out"
    return 0
  fi

  local raw="$out.raw"

  # U 盘侧四个引导文件允许是 DEBUG 构建：把它们的哈希替换成“仓库母版”的哈希。
  # 这样 U 盘 DEBUG 不报差异，而内置盘若混入 DEBUG 文件仍然会报。
  local b_oc="" b_boot="" b_rt="" b_cn="" b_root=""
  if [[ "$mode" == "usb" && -n "$base" ]]; then
    b_root="${base%/OC/config.plist}"
    if [[ -f "$b_root/OC/OpenCore.efi" ]]; then
      b_oc="$(shasum -a 256 "$b_root/OC/OpenCore.efi" | cut -d' ' -f1)"
    fi
    if [[ -f "$b_root/BOOT/BOOTx64.efi" ]]; then
      b_boot="$(shasum -a 256 "$b_root/BOOT/BOOTx64.efi" | cut -d' ' -f1)"
    fi
    if [[ -f "$b_root/OC/Drivers/OpenRuntime.efi" ]]; then
      b_rt="$(shasum -a 256 "$b_root/OC/Drivers/OpenRuntime.efi" | cut -d' ' -f1)"
    fi
    if [[ -f "$b_root/OC/Drivers/OpenCanopy.efi" ]]; then
      b_cn="$(shasum -a 256 "$b_root/OC/Drivers/OpenCanopy.efi" | cut -d' ' -f1)"
    fi
  fi

  ( cd "$root" && find . -type f ! -path './OC/config.plist' -exec shasum -a 256 {} + ) 2>/dev/null \
    | awk -v mode="$mode" -v h_oc="$b_oc" -v h_boot="$b_boot" -v h_rt="$b_rt" -v h_cn="$b_cn" '
        {
          h = $1
          sub(/^[0-9a-f]+  \.\//, "")
          p = $0
          if (p ~ /(^|\/)\._/)           next
          if (p ~ /(^|\/)\.DS_Store$/)   next
          if (p ~ /^\.Spotlight-V100\//) next
          if (p ~ /^\.fseventsd\//)      next
          if (p ~ /^\.Trashes\//)        next
          if (p ~ /(^|\/)config\.plist\.bak\./) next
          if (mode == "usb") {
            if (p == "OC/OpenCore.efi" && h_oc != "")           h = h_oc
            else if (p == "BOOT/BOOTx64.efi" && h_boot != "")   h = h_boot
            else if (p == "OC/Drivers/OpenRuntime.efi" && h_rt != "") h = h_rt
            else if (p == "OC/Drivers/OpenCanopy.efi" && h_cn != "")  h = h_cn
          }
          print p "\t" h
        }' > "$raw"

  if [[ -f "$root/OC/config.plist" ]]; then
    if norm_config "$root/OC/config.plist" "$out.norm" "$mode" "$base" 2>/dev/null; then
      printf 'OC/config.plist(除三码)\t%s\n' \
        "$(shasum -a 256 "$out.norm" | cut -d' ' -f1)" >> "$raw"
    else
      print -u2 "  提示: $root/OC/config.plist 归一化失败，按原字节参与比对"
      printf 'OC/config.plist\t%s\n' \
        "$(shasum -a 256 "$root/OC/config.plist" | cut -d' ' -f1)" >> "$raw"
    fi
    rm -f "$out.norm"
  fi

  # 精简清单内的路径不计入比对（三侧统一豁免），只统计数量用于提示
  local p h skipped=0
  : > "$out.f"
  while IFS=$'\t' read -r p h; do
    if lite_match "$p"; then
      skipped=$((skipped + 1))
      continue
    fi
    print -r -- "${p}"$'\t'"${h}" >> "$out.f"
  done < "$raw"
  LITE_N[$mode]=$skipped
  mv "$out.f" "$raw"

  LC_ALL=C sort -t $'\t' -k 1,1 "$raw" > "$out"
  rm -f "$raw"
}

MA="$WORK/a.tsv"; MB="$WORK/b.tsv"; MC="$WORK/c.tsv"
build_manifest "$A" "$MA" repo "$A/OC/config.plist"
build_manifest "$B" "$MB" int  "$A/OC/config.plist"
build_manifest "$C" "$MC" usb  "$A/OC/config.plist"

[[ -s "$MA" ]] || die "仓库 EFI 为空: $A"
[[ -s "$MB" ]] || die "内置盘 EFI 为空: $B"
[[ -s "$MC" ]] || die "U 盘 EFI 为空: $C"

print ""
print "  仓库 : $A"
print "  内置 : $B"
print "  U 盘 : $C"
if (( ${#LITE_EXACTS[@]} + ${#LITE_PREFIXES[@]} > 0 )); then
  print "  精简 : esp-lite.txt 忽略 $(( ${#LITE_EXACTS[@]} + ${#LITE_PREFIXES[@]} )) 条路径（仓库 ${LITE_N[repo]-0} / 内置 ${LITE_N[int]-0} / U 盘 ${LITE_N[usb]-0} 个文件不计入比对）"
fi

# ---- 4. 合并三份清单 ----
{
  awk -v loc=repo -F'\t' '{print loc "\t" $1 "\t" $2}' "$MA"
  awk -v loc=int  -F'\t' '{print loc "\t" $1 "\t" $2}' "$MB"
  awk -v loc=usb  -F'\t' '{print loc "\t" $1 "\t" $2}' "$MC"
} | LC_ALL=C sort -t $'\t' -k 2,2 -k 1,1 > "$WORK/sorted.tsv"

# ---- 5. 逐路径比对 ----
set +e
awk -F'\t' '
  {
    p = $2
    if (!(p in seen)) { seen[p] = 1; order[++n] = p }
    h[p, $1] = $3
  }
  END {
    same = 0; bad = 0; expd = 0; unexp = 0
    print ""
    printf "%-52s %-9s %-9s %-9s\n", "文件", "repo", "int", "usb"
    for (i = 1; i <= 110; i++) printf "-"
    printf "\n"
    for (i = 1; i <= n; i++) {
      p = order[i]
      a = ((p, "repo") in h) ? substr(h[p, "repo"], 1, 8) : "——"
      b = ((p, "int")  in h) ? substr(h[p, "int"],  1, 8) : "缺失"
      c = ((p, "usb")  in h) ? substr(h[p, "usb"],  1, 8) : "缺失"
      if (a == b && b == c) { same++; continue }
      bad++
      # 仅内置盘存在、且是 macOS 固件更新铺进 ESP 的文件 → 正常
      if (a == "——" && c == "缺失" && p ~ /^APPLE\//) expd++
      else unexp++
      printf "%-52s %-9s %-9s %-9s\n", substr(p, 1, 52), a, b, c
    }
    for (i = 1; i <= 110; i++) printf "-"
    printf "\n"
    printf "文件条目 %d   一致 %d   系统生成(仅内置盘) %d   异常 %d\n", n, same, expd, unexp
    exit (unexp == 0 ? 0 : 1)
  }
' "$WORK/sorted.tsv" > "$WORK/report.txt" 2>&1
RC=$?
set -e
cat "$WORK/report.txt"

# ---- 6. 三码对照（独立判定，不混进上面的哈希比较） ----
smb_get() {
  local cfg="$1" key="$2"
  [[ -f "$cfg" ]] || { print ""; return 0; }
  plutil -extract "PlatformInfo.Generic.$key" raw -o - "$cfg" 2>/dev/null || print ""
}
smb_show() {
  local v="$1"
  [[ -n "$v" ]] || { print "—"; return 0; }
  if (( ${#v} > 8 )); then print "${v:0:4}…${v: -4}"; else print "$v"; fi
}

CA="$A/OC/config.plist"; CB="$B/OC/config.plist"; CC="$C/OC/config.plist"

print ""
printf "%-20s %-16s %-16s %-16s\n" "三码字段" "repo" "int" "usb"
for i in {1..72}; do printf "-"; done; printf "\n"

SMB_MISMATCH=0
for k in $SMB_KEYS; do
  va=$(smb_get "$CA" "$k"); vb=$(smb_get "$CB" "$k"); vc=$(smb_get "$CC" "$k")
  printf "%-20s %-16s %-16s %-16s\n" "$k" "$(smb_show "$va")" "$(smb_show "$vb")" "$(smb_show "$vc")"
  [[ "$vb" == "$vc" && -n "$vb" ]] || SMB_MISMATCH=1
done
for i in {1..72}; do printf "-"; done; printf "\n"

print ""
print "口径: U 盘侧的排错开关（菜单 / Debug / boot-args / Quirks）与四个 DEBUG 引导文件属设计差异，已归一后再比。"
print "      esp-lite.txt 内的路径只在仓库留档，不计入比对（其 Kernel.Add 条目须 Enabled=false 才豁免）。"
if [[ $SMB_MISMATCH -eq 0 ]]; then
  print "三码: U 盘与内置盘一致（U 盘会以本机身份启动）"
else
  print "三码: U 盘与内置盘不一致 —— 需要跑 sudo ./tools/fix-usb-smbios.sh"
fi

print ""
if [[ $RC -eq 0 && $SMB_MISMATCH -eq 0 ]]; then
  print "结论: 三处符合设计 —— 除 macOS 自己写进内置盘 ESP 的固件更新文件外，内容一致，且三码正确。"
elif [[ $RC -eq 0 ]]; then
  print "结论: 内容一致，但 U 盘三码不是本机身份。"
else
  print "结论: 存在非预期差异，见上表（—— 表示该位置没有这个文件）。"
fi

[[ $RC -eq 0 && $SMB_MISMATCH -eq 0 ]] && exit 0
exit 1
