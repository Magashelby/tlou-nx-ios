#!/usr/bin/env python3
"""Shrink a PS4 The Last of Us Remastered (CUSA00557) folder on Windows for iOS.

Performs the same official shrinking pipeline as tools/pack/pack_game.sh +
games/tlou/scripts/smaller_textures.py + zero_skipped_mips.py + tools/pack/movies.sh,
entirely natively on Windows without Docker or C++ build tools:
  1. Copies small loose files (excluding eboot.bin and excluded speech languages).
  2. Packs *.psarc -> *.psarc.lz4b (RXLZ4BLK, 256 KiB LZ4-HC blocks, round-trip verified)
     while zeroing skipped top texture mips in a single pass.
  3. Generates edits.bin matching the packed archives.
  4. Re-encodes build/ps4/main/movie1/*.bsf using Intel QSV (h264_qsv) or libx264
     with exact frame count + SSIM >= 0.96 verification.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import os
import re
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

import lz4.block

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "games" / "tlou" / "scripts"))

import psarc  # noqa: E402
import smaller_textures as st  # noqa: E402

PACKED_MARK = b"RXLZ4BLK"
PACKED_END = b"RXLZ4END"
PACKED_LZ4 = 1
BLOCK_SIZE = 256 << 10
HEAD_FMT = "<8sIIQII"
FOOT_FMT = "<Q8s"
HEAD_SIZE = struct.calcsize(HEAD_FMT)
FOOT_SIZE = struct.calcsize(FOOT_FMT)
SSIM_MIN = 0.96
LOOK_AT = 2400
SSIM_RE = re.compile(r"All:([0-9.]+)")


def collect_zero_ranges_raw(src: Path, smallest: int) -> list[tuple[int, int]]:
    """Reuse smaller_textures.py rules directly on an unpacked .psarc."""
    if smallest <= 0:
        return []
    logical_size = src.stat().st_size
    arc = psarc.Archive(src)
    ranges: list[tuple[int, int]] = []
    kept_ranges: list[tuple[int, int]] = []
    try:
        for entry in arc.entries[1:]:
            if not st.DICTIONARY.search(entry.name):
                continue
            head = st.head_of(arc, entry)
            words = struct.unpack_from("<16I", head)
            head_len = entry.size - words[8]
            data_base = entry.offset + head_len
            for m in st.NAME.finditer(head):
                at = m.start() - st.DESCRIPTION
                if at < 0 or at % 4 or struct.unpack_from("<3I", head, at + 4) != st.MARKS:
                    continue
                off, size, _, kind, form, _, levels, width, height = struct.unpack_from("<Q8I", head, at + st.OFFSET)
                if kind != st.FLAT or form not in st.BLOCK_BYTES or levels < 2:
                    continue
                if not smallest <= max(width, height) < 2 * st.SKIP_FROM * smallest:
                    if size > 0:
                        kept_ranges.append((data_base + off, data_base + off + size))
                    continue
                if st.chain_bytes(width, height, levels, st.BLOCK_BYTES[form]) != size:
                    if size > 0:
                        kept_ranges.append((data_base + off, data_base + off + size))
                    continue
                top = st.level_bytes(width, height, st.BLOCK_BYTES[form])
                if top <= 0 or top >= size:
                    raise ValueError(f"invalid top mip size {top} of {size} in {entry.name}")
                z_start = data_base + off
                z_end = z_start + top
                k_start = z_end
                k_end = data_base + off + size
                if z_end > logical_size or k_end > logical_size:
                    raise ValueError(f"range outside archive in {entry.name}")
                ranges.append((z_start, z_end))
                kept_ranges.append((k_start, k_end))
    finally:
        arc.file.close()

    ranges.sort()
    for i in range(1, len(ranges)):
        if ranges[i][0] < ranges[i - 1][1]:
            raise ValueError(f"overlapping zero ranges: {ranges[i - 1]} and {ranges[i]}")

    kept_ranges.sort()
    j = 0
    for zs, ze in ranges:
        while j < len(kept_ranges) and kept_ranges[j][1] <= zs:
            j += 1
        if j < len(kept_ranges) and kept_ranges[j][0] < ze:
            raise ValueError(f"zero range {(zs, ze)} overlaps kept range {kept_ranges[j]}")

    return ranges


def valid_lz4b(path: Path, expected_logical_size: int) -> bool:
    if not path.is_file():
        return False
    file_size = path.stat().st_size
    if file_size < HEAD_SIZE + FOOT_SIZE:
        return False
    try:
        with path.open("rb") as f:
            mark, version, block_sz, logical_sz, count, zero = struct.unpack(HEAD_FMT, f.read(HEAD_SIZE))
            if mark != PACKED_MARK or version != PACKED_LZ4 or block_sz != BLOCK_SIZE or logical_sz != expected_logical_size or zero != 0:
                return False
            expected_count = (expected_logical_size + BLOCK_SIZE - 1) // BLOCK_SIZE
            if count != expected_count:
                return False
            f.seek(-FOOT_SIZE, os.SEEK_END)
            index_at, end_mark = struct.unpack(FOOT_FMT, f.read(FOOT_SIZE))
            if end_mark != PACKED_END:
                return False
            return index_at + count * 4 + FOOT_SIZE == file_size
    except OSError:
        return False


def compress_block(raw: bytes, level: int) -> bytes:
    plain = len(raw)
    comp = lz4.block.compress(raw, mode="high_compression", compression=level, store_size=False)
    if len(comp) < plain:
        check = lz4.block.decompress(comp, uncompressed_size=plain)
        if check != raw:
            raise ValueError("LZ4 round-trip mismatch")
        return comp
    return raw


def pack_psarc(src: Path, dst: Path, smallest: int, level: int, pool: concurrent.futures.ThreadPoolExecutor) -> tuple[int, int, int]:
    logical_size = src.stat().st_size
    if valid_lz4b(dst, logical_size):
        return logical_size, dst.stat().st_size, -1

    t0 = time.monotonic()
    ranges = collect_zero_ranges_raw(src, smallest)
    count = (logical_size + BLOCK_SIZE - 1) // BLOCK_SIZE
    head = struct.pack(HEAD_FMT, PACKED_MARK, PACKED_LZ4, BLOCK_SIZE, logical_size, count, 0)

    dst.parent.mkdir(parents=True, exist_ok=True)
    part = dst.with_suffix(dst.suffix + ".part")

    sizes: list[int] = []
    stored = 0
    zeroed_bytes = 0
    r_idx = 0
    batch_blocks = 32

    with src.open("rb") as fin, part.open("wb") as fout:
        fout.write(head)
        block_idx = 0
        while block_idx < count:
            n = min(batch_blocks, count - block_idx)
            batch: list[bytes] = []
            for _ in range(n):
                off = block_idx * BLOCK_SIZE
                plain_sz = min(BLOCK_SIZE, logical_size - off)
                raw = fin.read(plain_sz)
                if len(raw) != plain_sz:
                    raise ValueError(f"short read in {src} at offset {off}")
                end = off + plain_sz

                while r_idx < len(ranges) and ranges[r_idx][1] <= off:
                    r_idx += 1

                if r_idx < len(ranges) and ranges[r_idx][0] < end:
                    buf = bytearray(raw)
                    k = r_idx
                    while k < len(ranges) and ranges[k][0] < end:
                        a = max(off, ranges[k][0]) - off
                        b = min(end, ranges[k][1]) - off
                        buf[a:b] = b"\x00" * (b - a)
                        zeroed_bytes += b - a
                        k += 1
                    raw = bytes(buf)

                batch.append(raw)
                block_idx += 1

            compressed_batch = list(pool.map(lambda b: compress_block(b, level), batch))
            for chunk in compressed_batch:
                fout.write(chunk)
                sz = len(chunk)
                sizes.append(sz)
                stored += sz

        fout.write(struct.pack(f"<{count}I", *sizes))
        fout.write(struct.pack(FOOT_FMT, HEAD_SIZE + stored, PACKED_END))

    part.replace(dst)
    dt = time.monotonic() - t0
    out_size = dst.stat().st_size
    print(
        f"[PSARC] {src.name}: {logical_size / (1 << 20):.1f} -> {out_size / (1 << 20):.1f} MB "
        f"(zeroed {zeroed_bytes / (1 << 20):.1f} MB, {dt:.1f}s)",
        flush=True,
    )
    return logical_size, out_size, zeroed_bytes


def keep_speech_file(rel_posix: str, keep_langs: set[str]) -> bool:
    if not keep_langs:
        return True
    parts = rel_posix.split("/")
    if len(parts) >= 2 and parts[-2] == "speech" and parts[-1].endswith("-sp.psarc"):
        lang = parts[-1][:-len("-sp.psarc")]
        return lang in keep_langs
    return True


def probe_h264(path: Path) -> tuple[int, str, int]:
    proc = subprocess.run(
        [
            "ffprobe", "-v", "error", "-f", "h264", "-select_streams", "v:0",
            "-count_packets", "-show_entries", "stream=nb_read_packets,r_frame_rate,level",
            "-of", "default=nw=1", str(path),
        ],
        capture_output=True, text=True, check=True,
    )
    vals: dict[str, str] = {}
    for line in proc.stdout.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            vals[k.strip()] = v.strip()
    return int(vals["nb_read_packets"]), vals["r_frame_rate"], int(vals["level"])


def count_h264_frames(path: Path) -> int:
    proc = subprocess.run(
        [
            "ffprobe", "-v", "error", "-f", "h264", "-count_packets",
            "-show_entries", "stream=nb_read_packets", "-of", "csv=p=0", str(path),
        ],
        capture_output=True, text=True, check=True,
    )
    line = proc.stdout.strip().splitlines()[0].rstrip(",")
    return int(line)


def compute_ssim(encoded: Path, original: Path, total_frames: int) -> float:
    first = min(total_frames // 2, LOOK_AT)
    pick = f"select='between(n,{first},{first + 60})'"
    proc = subprocess.run(
        [
            "ffmpeg", "-nostdin", "-v", "info",
            "-r", "60", "-f", "h264", "-i", str(encoded),
            "-r", "60", "-f", "h264", "-i", str(original),
            "-lavfi", f"[0:v]{pick}[x];[1:v]{pick}[y];[x][y]ssim",
            "-frames:v", "60", "-f", "null", "NUL" if os.name == "nt" else "/dev/null",
        ],
        capture_output=True, text=True,
    )
    matches = SSIM_RE.findall(proc.stderr)
    return float(matches[-1]) if matches else 0.0


def encode_one_movie(src: Path, dst: Path, share: int, encoder: str, x264_threads: int) -> tuple[str, int, int, str]:
    src_size = src.stat().st_size
    if dst.is_file() and dst.stat().st_size > 0:
        return src.name, src_size, dst.stat().st_size, "cached"

    t0 = time.monotonic()
    dst.parent.mkdir(parents=True, exist_ok=True)
    part = dst.with_suffix(dst.suffix + ".part")
    before, ticks, level = probe_h264(src)
    num_s, den_s = ticks.split("/")
    num, den = int(num_s), int(den_s)
    speed = f"{num}/{den * 2}"

    attempts: list[tuple[str, int]] = []
    if encoder == "qsv":
        attempts.append(("qsv", share))
    attempts.append(("x264", share))
    attempts.append(("x264", min(share + 18, 70)))

    for enc_name, cur_share in attempts:
        bits = int(src_size * 8 * cur_share * (num / (den * 2)) / 100 / before)
        if enc_name == "qsv":
            enc_args = ["-c:v", "h264_qsv", "-preset", "medium"]
        else:
            enc_args = [
                "-c:v", "libx264", "-preset", "veryfast",
                "-threads", str(x264_threads),
                "-x264-params", "scenecut=0:weightp=0",
            ]
        cmd = [
            "ffmpeg", "-nostdin", "-v", "error", "-y",
            "-r", speed, "-f", "h264", "-i", str(src),
            "-fps_mode", "passthrough", "-frames:v", str(before),
            *enc_args, "-b:v", str(bits), "-profile:v", "high",
            "-g", "1000000", "-bf", "0",
            "-bsf:v", f"h264_metadata=tick_rate={ticks}:level={level}",
            "-f", "h264", str(part),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0 or not part.is_file() or part.stat().st_size == 0:
            continue
        after = count_h264_frames(part)
        if after != before:
            part.unlink(missing_ok=True)
            continue
        like = compute_ssim(part, src, before)
        if like >= SSIM_MIN:
            part.replace(dst)
            out_size = dst.stat().st_size
            dt = time.monotonic() - t0
            return (
                src.name, src_size, out_size,
                f"{enc_name} share={cur_share} {before}f ssim={like:.4f} {dt:.1f}s",
            )
        part.unlink(missing_ok=True)

    # Last resort: copy original untouched so cutscene is never broken
    shutil.copy2(src, part)
    part.replace(dst)
    return src.name, src_size, src_size, "copied-original"


def detect_qsv() -> bool:
    res = subprocess.run(
        [
            "ffmpeg", "-nostdin", "-v", "error",
            "-f", "lavfi", "-i", "testsrc=duration=0.2:size=640x360:rate=30",
            "-c:v", "h264_qsv", "-b:v", "1M", "-f", "h264",
            "NUL" if os.name == "nt" else "/dev/null",
        ],
        capture_output=True,
    )
    return res.returncode == 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Shrink PS4 TLOU CUSA00557 dump for iOS on Windows.")
    parser.add_argument("--src", type=Path, required=True, help="Original CUSA00557 folder")
    parser.add_argument("--dst", type=Path, required=True, help="Output shrunk folder")
    parser.add_argument("--keep-speech", type=str, default="russian", help="Comma-separated speech languages to keep (default: russian)")
    parser.add_argument("--smallest", type=int, default=512, help="Mip skip threshold for edits.bin + zeroing (0 to disable)")
    parser.add_argument("--share", type=int, default=37, help="Target movie bitrate percent of original (default: 37)")
    parser.add_argument("--lz4-level", type=int, default=9, help="LZ4 HC compression level (default: 9)")
    parser.add_argument("--threads", type=int, default=os.cpu_count() or 4, help="LZ4 worker threads")
    parser.add_argument("--movie-jobs", type=int, default=2, help="Parallel movie encode jobs")
    parser.add_argument("--skip-movies", action="store_true", help="Skip re-encoding .bsf movies")
    args = parser.parse_args()

    src_root = args.src.resolve()
    dst_root = args.dst.resolve()
    keep_langs = {x.strip().lower() for x in args.keep_speech.split(",") if x.strip()}

    if not (src_root / "data.psarc").is_file():
        print(f"ERROR: {src_root} does not contain data.psarc", file=sys.stderr)
        return 1

    dst_root.mkdir(parents=True, exist_ok=True)
    t_start = time.monotonic()

    loose_files: list[Path] = []
    psarc_files: list[Path] = []
    movie_files: list[Path] = []

    for path in sorted(src_root.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(src_root)
        rel_posix = rel.as_posix()
        if rel_posix == "eboot.bin":
            continue
        if path.suffix.lower() == ".bsf":
            movie_files.append(path)
        elif path.suffix.lower() == ".psarc":
            if not keep_speech_file(rel_posix, keep_langs):
                print(f"[SKIP] speech {rel_posix} ({path.stat().st_size / (1 << 20):.1f} MB)", flush=True)
                continue
            psarc_files.append(path)
        else:
            loose_files.append(path)

    print(
        f"Plan: {len(loose_files)} loose files, {len(psarc_files)} PSARC archives "
        f"(keep_speech={sorted(keep_langs)}), {len(movie_files)} BSF movies, "
        f"mip_skip={args.smallest}, threads={args.threads}",
        flush=True,
    )

    # 1. Copy loose files
    for src in loose_files:
        rel = src.relative_to(src_root)
        dst = dst_root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if not dst.is_file() or dst.stat().st_size != src.stat().st_size:
            shutil.copy2(src, dst)
    print(f"[LOOSE] Copied/verified {len(loose_files)} loose files.", flush=True)

    # 2. Pack PSARC archives with single-pass mip zeroing
    psarc_in = psarc_out = total_zeroed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.threads) as pool:
        for idx, src in enumerate(psarc_files, 1):
            rel = src.relative_to(src_root)
            dst = dst_root / (rel.as_posix() + ".lz4b")
            before, after, zeroed = pack_psarc(src, dst, args.smallest, args.lz4_level, pool)
            psarc_in += before
            psarc_out += after
            if zeroed >= 0:
                total_zeroed += zeroed
            else:
                print(f"[PSARC {idx}/{len(psarc_files)}] cached {dst.name} ({after / (1 << 20):.1f} MB)", flush=True)

    print(
        f"[PSARC DONE] {psarc_in / (1 << 30):.2f} -> {psarc_out / (1 << 30):.2f} GB "
        f"(zeroed {total_zeroed / (1 << 30):.2f} GB)",
        flush=True,
    )

    # 3. Generate edits.bin directly from finished packed archives (validates archives too!)
    if args.smallest > 0:
        edits_out = dst_root / "edits.bin"
        subprocess.run(
            [
                sys.executable,
                str(ROOT / "games" / "tlou" / "scripts" / "smaller_textures.py"),
                "--packed", str(dst_root),
                "--out", str(edits_out),
                "--smallest", str(args.smallest),
            ],
            check=True,
        )

    # 4. Re-encode BSF movies
    if not args.skip_movies and movie_files:
        encoder = "qsv" if detect_qsv() else "x264"
        jobs = args.movie_jobs if encoder == "qsv" else max(1, min(2, args.threads // 4))
        x264_threads = max(1, args.threads // jobs)
        print(f"[MOVIES] Encoding {len(movie_files)} movies with {encoder} (jobs={jobs}, share={args.share}%)...", flush=True)
        mov_in = mov_out = 0
        # Sort largest first so parallel jobs balance well
        ordered_movies = sorted(movie_files, key=lambda p: p.stat().st_size, reverse=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as mpool:
            futs = {
                mpool.submit(encode_one_movie, src, dst_root / src.relative_to(src_root), args.share, encoder, x264_threads): src
                for src in ordered_movies
            }
            done_cnt = 0
            for fut in concurrent.futures.as_completed(futs):
                name, before, after, info = fut.result()
                done_cnt += 1
                mov_in += before
                mov_out += after
                print(
                    f"[MOVIE {done_cnt}/{len(ordered_movies)}] {name}: "
                    f"{before / (1 << 20):.1f} -> {after / (1 << 20):.1f} MB ({info})",
                    flush=True,
                )
        print(f"[MOVIES DONE] {mov_in / (1 << 30):.2f} -> {mov_out / (1 << 30):.2f} GB", flush=True)

    # Final totals
    total_src = sum(p.stat().st_size for p in src_root.rglob("*") if p.is_file())
    total_dst = sum(p.stat().st_size for p in dst_root.rglob("*") if p.is_file())
    elapsed = time.monotonic() - t_start
    print(
        f"\nALL DONE in {elapsed / 60:.1f} min!\n"
        f"Source: {src_root} = {total_src / (1 << 30):.2f} GB\n"
        f"Output: {dst_root} = {total_dst / (1 << 30):.2f} GB (saved {(total_src - total_dst) / (1 << 30):.2f} GB)",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
