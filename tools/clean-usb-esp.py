#!/usr/bin/env python3
"""按 tools/esp-lite.txt 清理一块 ESP（默认 U 盘那份），并剪掉 config.plist 中因此悬空的 Kernel.Add。

只做减法：删清单项、删 AppleDouble(._*) 垃圾、剪 Kernel.Add。
不推送任何仓库内容，不碰三码。

用法: clean-usb-esp.py <ESP 挂载点> [--dry-run]
例如: clean-usb-esp.py /Volumes/EFI-USB --dry-run
"""
import os
import plistlib
import re
import sys

LITE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "esp-lite.txt")


def load_lite():
    exacts, prefixes = [], []
    with open(LITE, encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            if line.endswith("*"):
                prefixes.append(line[:-1])
            else:
                exacts.append(line)
    return exacts, prefixes


def expand(root, exacts, prefixes):
    """把清单展开成目标侧实际存在的路径列表。"""
    hits = []
    for x in exacts:
        if "*" in x:  # 形如 OC/config.plist.bak.* 的 glob
            pat = re.compile(re.escape(x).replace(r"\*", ".*") + "$")
            for dirpath, _, files in os.walk(root):
                for fn in files:
                    rel = os.path.relpath(os.path.join(dirpath, fn), root)
                    if pat.match(rel):
                        hits.append(rel)
        else:
            p = os.path.join(root, x)
            if os.path.isfile(p):
                hits.append(x)
    for pre in prefixes:
        p = os.path.join(root, pre.rstrip("/"))
        if os.path.isdir(p):
            for dirpath, _, files in os.walk(p):
                for fn in files:
                    hits.append(os.path.relpath(os.path.join(dirpath, fn), root))
    return sorted(set(hits))


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    root = sys.argv[1].rstrip("/")
    dry = "--dry-run" in sys.argv
    efi = os.path.join(root, "EFI")
    if not os.path.isdir(os.path.join(efi, "OC")):
        sys.exit("错误: %s 下没有 EFI/OC，挂载点不对？" % root)

    exacts, prefixes = load_lite()
    hits = expand(efi, exacts, prefixes)
    junk = []
    for dirpath, _, files in os.walk(efi):
        for fn in files:
            if fn.startswith("._") or fn == ".DS_Store":
                junk.append(os.path.relpath(os.path.join(dirpath, fn), efi))
    junk.sort()

    print("挂载点: %s   模式: %s" % (root, "dry-run" if dry else "实际执行"))
    print("\n[1] 清单项 %d 个文件:" % len(hits))
    for h in hits:
        print("    - EFI/" + h)
    print("\n[2] AppleDouble 垃圾 %d 个:" % len(junk))
    for j in junk:
        print("    - EFI/" + j)

    if dry:
        print("\n[dry-run] 未改动任何文件")
        return

    for h in hits:
        p = os.path.join(efi, h)
        if os.path.isfile(p):
            os.remove(p)
    for j in junk:
        p = os.path.join(efi, j)
        if os.path.isfile(p):
            os.remove(p)

    # 清掉删空的 kext / 空目录
    removed_dirs = []
    for pre in prefixes:
        d = os.path.join(efi, pre.rstrip("/"))
        if os.path.isdir(d) and not os.listdir(d):
            os.rmdir(d)
            removed_dirs.append(pre)

    # 剪 Kernel.Add：指向已不存在 kext 的条目
    cfg = os.path.join(efi, "OC", "config.plist")
    with open(cfg, "rb") as f:
        d = plistlib.load(f)
    add = d.get("Kernel", {}).get("Add", [])
    kept, dropped = [], []
    for e in add:
        bp = e.get("BundlePath", "")
        if bp and not os.path.exists(os.path.join(efi, "OC", "Kexts", bp)):
            dropped.append(bp)
        else:
            kept.append(e)
    if dropped:
        d["Kernel"]["Add"] = kept
        with open(cfg, "wb") as f:
            plistlib.dump(d, f, fmt=plistlib.FMT_XML, sort_keys=False)

    print("\n完成:")
    print("    删除文件 %d 个（清单 %d + 垃圾 %d）" % (len(hits) + len(junk), len(hits), len(junk)))
    if removed_dirs:
        print("    删除空目录 %d 个: %s" % (len(removed_dirs), ", ".join(removed_dirs)))
    print("    Kernel.Add: %d -> %d 条，剔除 %s" % (len(add), len(kept), ", ".join(dropped) or "无"))
    print("    剩余文件总数: %d" % sum(len(fs) for _, _, fs in os.walk(efi)))


if __name__ == "__main__":
    main()
