#!/usr/bin/env python3
"""APK v3 (ADB) 容器完整性校验 —— 发布前门禁。

背景：OpenWrt 25.12 的 apk 包是 "ADBd" + raw DEFLATE 流（解压后为 ADB 文件格式）。
apk-tools 3.0.5 的 deflate 读取器按「可拼接流」实现（io_gunzip.c：Z_STREAM_END 后
重新 inflateInit 继续读），所以 deflate 流结束后任何多余字节都会被当作下一个流头，
解析失败 → "file format is invalid or inconsistent"（APKE_FORMAT_INVALID）。

典型症状：apk add /tmp/xxx.apk 报该错误，而 apk adbdump / apk manifest 正常
（它们走 mmap 只读元数据，不扫完整数据流，因此 INDEX 校验拦不住）。

实测案例：luci-app-mihomo 1.1-r8 的发布资产在 deflate 流结束后多 4 字节
（4f d6 5f 01），设备端安装失败；同一次构建的 mihomo 包与之前的 r7 包均干净。
去掉 4 字节后安装通过（ADB 元数据与包内容零改动）。

检查项：
1. ADBd → 解压必须 eof=True 且 unused_data 为空；
2. 解压出的 ADB 文件头 magic = 0x2e424441，schema 非 0；
3. 逐块走 ADB block，必须恰好走到末尾（无越界、无残余）；
4. ADB. → 无压缩直接走 2/3；ADBc → 解析压缩规格后同 1。
"""
import os
import struct
import sys
import zlib

MAGIC = 0x2E424441


def check_adb(data: bytes):
    if len(data) < 8:
        return False, "ADB 数据过短"
    magic, schema = struct.unpack("<II", data[:8])
    if magic != MAGIC:
        return False, f"ADB 头 magic 错误: {magic:08x}"
    if schema == 0:
        return False, "ADB 头 schema 为 0"
    pos, n = 8, 0
    while pos + 4 <= len(data):
        ts, = struct.unpack("<I", data[pos:pos + 4])
        if (ts >> 30) == 3:
            if pos + 16 > len(data):
                return False, f"块 {n} 扩展头越界"
            xsz, = struct.unpack("<Q", data[pos + 8:pos + 16])
            total = (xsz + 7) // 8 * 8
        else:
            total = ((ts & 0x3FFFFFFF) + 7) // 8 * 8
        if pos + total > len(data):
            return False, f"块 {n}（偏移 {pos}）越过数据末尾 {pos + total - len(data)} 字节"
        pos += total
        n += 1
    if pos != len(data):
        return False, f"块链结束后仍有 {len(data) - pos} 字节残余"
    if n == 0:
        return False, "没有任何 ADB 块"
    return True, f"OK（{n} 个块，{len(data)} 字节）"


def check_stream(raw: bytes):
    """raw = 文件前 3 字节 'ADB' 之后的部分。"""
    if raw[:1] == b"d":
        dec = zlib.decompressobj(-15)
        try:
            data = dec.decompress(raw[1:]) + dec.flush()
        except zlib.error as e:
            return False, f"deflate 解压失败: {e}"
        if not dec.eof:
            return False, "deflate 流未正常结束（文件被截断）"
        if dec.unused_data:
            return False, (
                f"deflate 流结束后有 {len(dec.unused_data)} 字节多余数据: "
                f"{dec.unused_data[:8].hex()}"
            )
        return check_adb(data)
    if raw[:1] == b"c":
        if len(raw) < 3:
            return False, "ADBc 规格头不完整"
        alg, body = raw[1], raw[3:]
        if alg == 0:
            return check_adb(body)
        if alg == 1:
            dec = zlib.decompressobj(-15)
            try:
                data = dec.decompress(body) + dec.flush()
            except zlib.error as e:
                return False, f"ADBc/deflate 解压失败: {e}"
            if not dec.eof or dec.unused_data:
                return False, "ADBc/deflate 流结尾异常"
            return check_adb(data)
        return True, f"ADBc alg={alg}（未内建解码，跳过内容检查）"
    return check_adb(raw)


def check_file(path: str):
    with open(path, "rb") as f:
        data = f.read()
    if data[:3] != b"ADB":
        return True, "非 ADB v3 容器（v2 ipk？），跳过"
    return check_stream(data[3:])


def main(paths):
    bad = 0
    for p in paths:
        ok, msg = check_file(p)
        print(f"{'OK  ' if ok else 'FAIL'} {os.path.basename(p)}: {msg}")
        if not ok:
            bad += 1
    if bad:
        print(
            f"::error::{bad} 个 APK 容器不完整（见上）。"
            "apk-tools 会把 deflate 流尾部的多余字节当作下一个流，安装时报 "
            "\"file format is invalid or inconsistent\"。请重跑构建；若稳定复现，"
            "查 SDK 打包环节是否二次写入未截断。",
            file=sys.stderr,
        )
    return 1 if bad else 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("usage: check-apk-container.py <file.apk> [...]", file=sys.stderr)
        sys.exit(2)
    sys.exit(main(sys.argv[1:]))
