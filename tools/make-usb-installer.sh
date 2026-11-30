#!/bin/zsh
# make-usb-installer.sh — 制作 OpenCore + macOS 安装盘（黑苹果）
#
# 用法:
#   ./make-usb-installer.sh /dev/diskN            # 实际执行
#   ./make-usb-installer.sh /dev/diskN --dry-run  # 只检查，不抹盘
#
# 会做四件事:
#   1. 校验目标盘（外接、容量、非内置盘）
#   2. 抹成 GPT + HFS+，写入 macOS 安装器
#   3. 把仓库的 EFI 拷进 U 盘 ESP 分区
#   4. 校验引导文件完整性
#
# 破坏性操作: 会抹掉目标盘全部数据，需手动输入确认。

set -euo pipefail

REPO_DIR="${0:A:h:h}"
EFI_SRC="$REPO_DIR/EFI"
INSTALLER_APP="${INSTALLER_APP:-/Applications/Install macOS Sequoia.app}"
TARGET=""
DRY_RUN=0
MIN_BYTES=$((16 * 1000 * 1000 * 1000))

die()  { print -u2 "错误: $*"; exit 1 }
info() { print "  $*" }
step() { print "\n[$1] $2" }

# 从安装器的 SharedSupport.dmg 内嵌资产清单中读真实系统版本。
# InstallAssistant.app 的 CFBundleShortVersionString 是外壳版本（如 20.8.12），
# DTPlatformVersion 只到 minor（如 15.8），都不代表实际 payload。
# 权威来源是 com_apple_MobileAsset_MacSoftwareUpdate.xml 里的 <key>Build</key>。
detect_payload_version() {
  local app="$1" dmg mp build
  dmg="$app/Contents/SharedSupport/SharedSupport.dmg"
  [[ -f "$dmg" ]] || { print ""; return 0; }

  mp=$(hdiutil attach -readonly -nobrowse -noautoopen "$dmg" 2>/dev/null \
        | awk -F'\t' 'END{print $NF}')
  [[ -n "$mp" && -d "$mp" ]] || { print ""; return 0; }

  build=$(grep -oE '<string>2[0-9][A-Z][0-9]{3,}</string>' \
            "$mp/com_apple_MobileAsset_MacSoftwareUpdate/com_apple_MobileAsset_MacSoftwareUpdate.xml" 2>/dev/null \
          | sed -E 's#</?string>##g' | sort -u | grep -vE '^24P|^26B' | head -1)

  hdiutil detach "$mp" -quiet 2>/dev/null || hdiutil detach "$mp" -force -quiet 2>/dev/null

  print "${build:-}"
}


for arg in "$@"; do
  case "$arg" in
    -n|--dry-run) DRY_RUN=1 ;;
    /dev/disk[0-9]*) TARGET="$arg" ;;
    -h|--help)
      print "用法: ${0:t} /dev/diskN [--dry-run]"
      print ""
      print "  /dev/diskN   目标 U 盘（用 diskutil list 查）"
      print "  --dry-run    只做检查，不抹盘不写入"
      exit 0 ;;
    *) die "无法识别的参数: ${arg}（用 --help 查看用法）" ;;
  esac
done

[[ -n "$TARGET" ]] || die "未指定目标盘。用法: ${0:t} /dev/diskN"

# ---- 1. 校验目标盘 ----
step 1 "校验目标盘 $TARGET"

[[ "$TARGET" == "/dev/disk0" ]] && die "disk0 是内置系统盘，拒绝操作"

diskutil info "$TARGET" >/dev/null 2>&1 || die "$TARGET 不存在"

# 统一走 plist 解析，避免从 "32.2 GB (32212254720 Bytes) (exactly ...)"
# 这类复合字符串里抠数字，把多段数字拼成一个荒谬的值。
INFO_PLIST=$(diskutil info -plist "$TARGET" 2>/dev/null) || die "无法读取 $TARGET 信息"

plist_int() {
  print -r -- "$INFO_PLIST" | plutil -extract "$1" raw - 2>/dev/null || print ""
}
plist_str() {
  print -r -- "$INFO_PLIST" | plutil -extract "$1" raw - 2>/dev/null || print ""
}

IS_INTERNAL=$(plist_int Internal)
IS_REMOVABLE=$(plist_int RemovableMedia)
SIZE_BYTES=$(plist_int TotalSize)
DEVICE_NAME=$(plist_str MediaName)

human_size() {
  local b=${1:-0}
  if (( b >= 1000000000 )); then
    printf "%.1f GB" $(( b / 1000000000.0 ))
  elif (( b >= 1000000 )); then
    printf "%.1f MB" $(( b / 1000000.0 ))
  else
    printf "%d B" "$b"
  fi
}

info "设备名   : ${DEVICE_NAME:-未知}"
info "总容量   : $(human_size "${SIZE_BYTES:-0}") (${SIZE_BYTES:-0} Bytes)"
info "内置     : $([[ "${IS_INTERNAL:-true}" == "true" ]] && print "是" || print "否")"
info "可移除   : $([[ "${IS_REMOVABLE:-false}" == "true" ]] && print "是" || print "否")"

# plutil -extract raw 返回 true/false（JSON 语义），不是 0/1。
# Internal 字段缺失时必须按内置处理（宁可拒绝，不可误抹）。
[[ "${IS_INTERNAL:-true}" != "false" ]] && die "$TARGET 是内置磁盘（或无法确认外接），拒绝操作"
[[ "${SIZE_BYTES:-0}" -lt "$MIN_BYTES" ]] && die "容量不足 16GB，macOS 安装器放不下"

# 确认没有已挂载的卷在用（除了 EFI）
MOUNTED=$(diskutil list "$TARGET" | awk '/Apple_/ {print $NF}' | tr '\n' ' ')
[[ -n "$MOUNTED" ]] && info "当前卷     : $MOUNTED"

# ---- 2. 校验安装器 ----
step 2 "校验安装器"

[[ -d "$INSTALLER_APP" ]] || die "找不到安装器: $INSTALLER_APP
  先下载: softwareupdate --fetch-full-installer --full-installer-version 15.8.3"

INSTALLER_VER=$(defaults read "$INSTALLER_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "未知")

# 从 SharedSupport.dmg 的资产清单里读出真实系统版本（外壳版本号不可信）
PAYLOAD_VER=$(detect_payload_version "$INSTALLER_APP")

info "安装器   : ${INSTALLER_APP:t}"
info "外壳版本 : $INSTALLER_VER"
info "系统版本 : ${PAYLOAD_VER:-未能读取}"

[[ -x "$INSTALLER_APP/Contents/Resources/createinstallmedia" ]] || die "安装器缺少 createinstallmedia"
[[ -s "$INSTALLER_APP/Contents/SharedSupport/SharedSupport.dmg" ]] || die "安装器缺少 SharedSupport.dmg"

# ---- 3. 校验 EFI ----
step 3 "校验仓库 EFI"

[[ -f "$EFI_SRC/BOOT/BOOTx64.efi" ]] || die "缺少 $EFI_SRC/BOOT/BOOTx64.efi"
[[ -f "$EFI_SRC/OC/config.plist" ]]   || die "缺少 $EFI_SRC/OC/config.plist"
info "EFI 大小 : $(du -sh "$EFI_SRC" | cut -f1)"

print "\n-------------------------------------------"
print "即将抹掉: $TARGET  ($(human_size "${SIZE_BYTES:-0}"))"
print "U 盘上所有数据将永久丢失，不可恢复。"
print "-------------------------------------------"

if [[ $DRY_RUN -eq 1 ]]; then
  print "\n[dry-run] 检查通过，未做任何改动。"
  exit 0
fi

print ""
read -r "CONFIRM?输入 ERASE 确认抹盘: "
[[ "$CONFIRM" == "ERASE" ]] || die "已取消"

# ---- 4. 抹盘 ----
step 4 "抹盘（GPT + HFS+）"
sudo diskutil eraseDisk JHFS+ INSTALLER GPT "$TARGET"
sleep 2

# ---- 5. 写入安装器 ----
step 5 "写入 macOS 安装器（约 10-20 分钟）"
sudo "$INSTALLER_APP/Contents/Resources/createinstallmedia" \
     --volume /Volumes/INSTALLER \
     --nointeraction

# ---- 6. 挂载 U 盘 ESP ----
step 6 "挂载 U 盘 EFI 分区"

EFI_PART=$(diskutil list "$TARGET" | awk '/EFI /{print $NF; exit}')
[[ -n "$EFI_PART" ]] || die "找不到 U 盘的 EFI 分区"

# 固定挂载点，不使用 /Volumes/EFI。
# 若 /Volumes/EFI 已被别的 ESP（例如内置盘）占用，diskutil 会静默挂到 "EFI 1"，
# 随后 rm -rf /Volumes/EFI/EFI 删的就是内置盘的引导 —— 绝对要避开。
EFI_MP="/tmp/oc-usb-efi.$$"
mkdir -p "$EFI_MP"
cleanup_mnt() { sudo diskutil unmount "$EFI_MP" >/dev/null 2>&1 || true; rmdir "$EFI_MP" 2>/dev/null || true; }
trap cleanup_mnt EXIT

# ESP 只有 root 能挂载，也只有 root 能写入
sudo diskutil mount -mountPoint "$EFI_MP" "$EFI_PART" >/dev/null || die "挂载 $EFI_PART 失败"

# 二次确认：挂上的确实是 U 盘那个分区，不是别的 ESP
ACTUAL_DEV=$(diskutil info -plist "$EFI_MP" 2>/dev/null | plutil -extract ParentWholeDisk raw - 2>/dev/null || print "")
[[ "$ACTUAL_DEV" == "${TARGET#/dev/}" ]] || die "${EFI_MP} 挂载的设备是 ${ACTUAL_DEV:-未知}，不是 ${TARGET}，已中止"
[[ -d "$EFI_MP" ]] || die "$EFI_MP 不存在"

# ---- 7. 拷入 OpenCore ----
step 7 "拷入 OpenCore EFI"

sudo rm -rf "$EFI_MP/EFI"
sudo cp -R "$EFI_SRC" "$EFI_MP/EFI"

# 清掉不该带上 U 盘的东西：config.plist.bak.* 是本地备份，里面是旧三码。
# config-双系统/Intel网卡*.plist 保留 —— 内置盘上也有，保持一致。
sudo rm -f "$EFI_MP"/EFI/OC/config.plist.bak.* 2>/dev/null || true

# U 盘专用引导开关：内置盘 ShowPicker=false / Timeout=0（开机直进系统），
# 照抄到安装盘会导致选 U 盘后看不到菜单。这里只改 U 盘侧。
USBCFG="$EFI_MP/EFI/OC/config.plist"
sudo plutil -replace Misc.Boot.ShowPicker -bool true "$USBCFG" \
  || die "设置 ShowPicker 失败"
sudo plutil -replace Misc.Boot.Timeout -integer 5 "$USBCFG" \
  || die "设置 Timeout 失败"
info "引导器: ShowPicker=true / Timeout=5 秒（仅 U 盘）"

# 注意: 此时 config.plist 里是仓库那套"公开三码"，不是本机身份。
# 首次引导前需执行: sudo tools/fix-usb-smbios.sh

# ---- 8. 校验 ----
step 8 "校验结果"

FAIL=0
for f in EFI/BOOT/BOOTx64.efi EFI/OC/config.plist EFI/OC/OpenCore.efi; do
  if [[ -f "$EFI_MP/$f" ]]; then
    info "OK    $f"
  else
    print -u2 "  缺失  $f"
    FAIL=1
  fi
done

KEXT_CNT=$(ls -1 "$EFI_MP/EFI/OC/Kexts" 2>/dev/null | wc -l | tr -d ' ')
info "Kexts: $KEXT_CNT 个"

sync
cleanup_mnt
trap - EXIT

print ""
if [[ $FAIL -eq 0 ]]; then
  print "完成。U 盘已就绪:"
  print "  - 引导: OpenCore（ESP 分区 ${EFI_PART}）"
  print "  - 安装: macOS ${PAYLOAD_VER:-$INSTALLER_VER}"
  print ""
  print "开机按 F10 选 U 盘启动，进入 OpenCore 菜单后选对应项。"
else
  die "校验未通过，检查上面的缺失项"
fi
