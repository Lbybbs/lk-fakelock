#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把源码版脚本打成分发版（awk 核心 gzip + base64 混淆）。

用法:
    python3 build_dist.py                          # 源 patch_fakelock_android.sh -> dist/ 同名
    python3 build_dist.py -i a.sh -o b.sh          # 指定输入输出
    python3 build_dist.py --no-obfuscate           # 只复制，不混淆（方便对比调试）

作者: Lbybbs（酷安 @Awa昴）
仓库: https://github.com/Lbybbs/lk-fakelock
"""
import argparse
import base64
import gzip
import hashlib
import os
import sys

BEGIN = "cat > \"$AWK_P\" <<'AWK'\n"
END = "\nAWK\n"


def main():
    ap = argparse.ArgumentParser(description="生成 lk-fakelock 分发版脚本")
    ap.add_argument('-i', '--input', default='patch_fakelock_android.sh')
    ap.add_argument('-o', '--output', default=None,
                    help='默认输出到 dist/<同名>')
    ap.add_argument('--no-obfuscate', action='store_true')
    args = ap.parse_args()

    src = open(args.input, 'r', encoding='utf-8').read()
    i = src.find(BEGIN)
    if i < 0:
        sys.exit('[-] 源脚本里找不到 awk 段标记')
    j = src.find(END, i)
    if j < 0:
        sys.exit('[-] 源脚本 awk 段没有结束标记')
    awk = src[i + len(BEGIN):j]
    head = src[:i]
    tail = src[j + len(END):]

    if args.no_obfuscate:
        out = src
    else:
        blob = base64.b64encode(gzip.compress(awk.encode('utf-8'), 9)).decode('ascii')
        # 单行，避免某些 shell 对续行处理不一致
        body = (
            "# ---- 核心已混淆（gzip + base64），源码见仓库 ----\n"
            "AWK_B64='%s'\n"
            "printf '%%s' \"$AWK_B64\" | base64 -d | gzip -d > \"$AWK_P\" 2>/dev/null || {\n"
            "    echo \"[!] 核心解包失败：脚本可能被改动过\" >&2\n"
            "    exit 1\n"
            "}\n" % blob
        )
        out = head + body + tail
        out = out.replace(
            'APP_NAME="lk-fakelock"',
            'APP_NAME="lk-fakelock"').replace(
            'VERSION="1.1.0"', 'VERSION="1.1.0"\nDIST_BUILD=1', 1)

    base = os.path.basename(args.input)
    root, ext = os.path.splitext(base)
    dst = args.output or os.path.join('dist', f'{root}.dist{ext}')
    os.makedirs(os.path.dirname(dst) or '.', exist_ok=True)
    with open(dst, 'w', encoding='utf-8') as f:
        f.write(out)
    os.chmod(dst, 0o755)

    raw = open(dst, 'rb').read()
    print(f'[+] 已生成: {dst}  ({len(raw)} 字节)')
    print(f'    sha256: {hashlib.sha256(raw).hexdigest()}')
    print('    把上面这行哈希追加进仓库的 SHA256SUMS，客户端就能在线校验喵～')


if __name__ == '__main__':
    main()
