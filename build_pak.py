"""Pure-Python UE5.4 Pak v11 builder and Aurora ZIP packager for SPFirstPerson.

Produces unencrypted UE5.4 pak v11 archives compatible with Silver Palace / Aurora,
without invoking UnrealPak.exe and without modifying any game files.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import struct
import sys
import zipfile
from pathlib import Path
from typing import Dict, List, Tuple

if sys.stdout and hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
if sys.stderr and hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")

PAK_MAGIC = 0x5A6F12E1
PAK_VERSION_FNV_BUG_FIX = 11
DEFAULT_MOUNT = "../../../SilverPalace/Content/ScriptBytecode/PC/"
DEFAULT_SEED = 0x5350484D  # Matches UE5.4 Silver Palace community pak seed convention
FOOTER_SIZE = 221
ROOT_DIR = Path(__file__).resolve().parent


def fnv64_ue_path(filename: str, seed: int) -> int:
    """Compute UE5 FPakFile path hash (FNV-1a 64 over lowercase UTF-16LE with offset + seed)."""
    h = (0xCBF29CE484222325 + seed) & 0xFFFFFFFFFFFFFFFF
    for b in filename.lower().encode("utf-16le"):
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def fstring(text: str) -> bytes:
    """Serialize an ASCII/UTF-8 UE FString with trailing NUL."""
    raw = text.encode("utf-8") + b"\x00"
    return struct.pack("<i", len(raw)) + raw


def read_fstring(buf: bytes, pos: int) -> Tuple[str, int]:
    (length,) = struct.unpack_from("<i", buf, pos)
    pos += 4
    if length == 0:
        return "", pos
    if length < 0:
        nbytes = (-length) * 2
        return buf[pos : pos + nbytes].decode("utf-16le", "replace").rstrip("\x00"), pos + nbytes
    return buf[pos : pos + length].decode("utf-8", "replace").rstrip("\x00"), pos + length


def pak_entry_header(data: bytes) -> bytes:
    """Build uncompressed FPakEntry header (v11, offset=0 relative to payload start)."""
    size = len(data)
    sha1 = hashlib.sha1(data).digest()
    # offset(8), size(8), uncompressed_size(8), compression_method(4), sha1(20), flags(1), comp_block_size(4)
    return struct.pack("<QQQI", 0, size, size, 0) + sha1 + struct.pack("<BI", 0, 0)


def encoded_entry(offset: int, size: int) -> bytes:
    """Encode an uncompressed FPakEntry into Pak v11 EncodedPakEntries format."""
    use_off_32 = offset <= 0xFFFFFFFF
    use_size_32 = size <= 0xFFFFFFFF
    # Bit 31: bOffset32BitSafe, Bit 30: bUncompressedSize32BitSafe, Bit 29: bSize32BitSafe
    flags = 0
    if use_off_32:
        flags |= 1 << 31
    if use_size_32:
        flags |= 1 << 30
    if use_size_32:
        flags |= 1 << 29
    out = bytearray(struct.pack("<I", flags))
    out += struct.pack("<I" if use_off_32 else "<Q", offset)
    out += struct.pack("<I" if use_size_32 else "<Q", size)
    return bytes(out)


def build_pak_v11(
    files: Dict[str, bytes],
    mount_point: str = DEFAULT_MOUNT,
    path_hash_seed: int = DEFAULT_SEED,
) -> bytes:
    """Build an unencrypted UE5.4 Pak v11 archive in memory.

    Keys in `files` are filenames relative to `mount_point` (e.g. "SPFirstPerson.luac").
    """
    if not files:
        raise ValueError("Cannot build an empty pak archive.")

    payload = bytearray()
    entries: List[Tuple[str, int, int]] = []
    for rel_name in sorted(files.keys()):
        norm = rel_name.replace("\\", "/").lstrip("/")
        data = files[rel_name]
        offset = len(payload)
        payload += pak_entry_header(data)
        payload += data
        entries.append((norm, offset, len(data)))

    # Build EncodedPakEntries and map relative paths to entry locations
    encoded = bytearray()
    dir_map: Dict[str, List[Tuple[str, int]]] = {}
    ph_items: List[Tuple[int, int]] = []
    for norm, offset, size in entries:
        loc = len(encoded)
        encoded += encoded_entry(offset, size)
        if "/" in norm:
            dname, fname = norm.rsplit("/", 1)
            dir_key = f"/{dname}/"
        else:
            dir_key = "/"
            fname = norm
        dir_map.setdefault(dir_key, []).append((fname, loc))
        ph_items.append((fnv64_ue_path(norm, path_hash_seed), loc))

    # Build PathHashIndex (count + (hash64, loc32) pairs + trailing HasFullDir=0)
    ph_buf = bytearray(struct.pack("<I", len(ph_items)))
    for h, loc in ph_items:
        ph_buf += struct.pack("<Qi", h, loc)
    ph_buf += struct.pack("<I", 0)

    # Build FullDirectoryIndex
    fd_buf = bytearray(struct.pack("<I", len(dir_map)))
    for dir_key in sorted(dir_map.keys()):
        f_list = dir_map[dir_key]
        fd_buf += fstring(dir_key)
        fd_buf += struct.pack("<I", len(f_list))
        for fname, loc in f_list:
            fd_buf += fstring(fname)
            fd_buf += struct.pack("<i", loc)

    # Reserve primary index offset
    idx_off = len(payload)
    # Build primary index with placeholders to determine final size
    def serialize_primary(ph_off: int, fd_off: int) -> bytes:
        buf = bytearray()
        buf += fstring(mount_point)
        buf += struct.pack("<IQI", len(entries), path_hash_seed, 1)
        buf += struct.pack("<QQ", ph_off, len(ph_buf)) + hashlib.sha1(ph_buf).digest()
        buf += struct.pack("<I", 1)
        buf += struct.pack("<QQ", fd_off, len(fd_buf)) + hashlib.sha1(fd_buf).digest()
        buf += struct.pack("<I", len(encoded)) + encoded
        buf += struct.pack("<I", 0)  # NumNonEncodedEntries
        return bytes(buf)

    primary_placeholder = serialize_primary(0, 0)
    ph_off = idx_off + len(primary_placeholder)
    fd_off = ph_off + len(ph_buf)
    primary = serialize_primary(ph_off, fd_off)
    if len(primary) != len(primary_placeholder):
        raise AssertionError("Primary index size changed unexpectedly.")

    # Build 221-byte v11 footer (16B GUID + 1B bEncryptedIndex + 4B magic + 4B ver + 8B off + 8B sz + 20B sha1 + 160B compression names)
    footer = bytearray()
    footer += b"\x00" * 16  # EncryptionKeyGuid
    footer += struct.pack("<B", 0)  # bEncryptedIndex = false
    footer += struct.pack("<IIQQ", PAK_MAGIC, PAK_VERSION_FNV_BUG_FIX, idx_off, len(primary))
    footer += hashlib.sha1(primary).digest()
    footer += b"\x00" * (FOOTER_SIZE - len(footer))
    if len(footer) != FOOTER_SIZE:
        raise AssertionError(f"Unexpected footer size: {len(footer)}")

    return bytes(payload) + primary + bytes(ph_buf) + bytes(fd_buf) + bytes(footer)


def parse_pak_v11(data: bytes) -> Dict[str, object]:
    """Parse an unencrypted UE5.4 Pak v11 archive for verification."""
    tail = data[-FOOTER_SIZE:]
    magic_pos = tail.find(struct.pack("<I", PAK_MAGIC))
    if magic_pos < 1:
        raise ValueError("Pak magic not found in footer.")
    b_encrypted = tail[magic_pos - 1]
    if b_encrypted != 0:
        raise ValueError("Only unencrypted pak files are supported by parse_pak_v11.")
    ver, idx_off, idx_sz = struct.unpack_from("<IQQ", tail, magic_pos + 4)
    idx_sha = tail[magic_pos + 24 : magic_pos + 44]
    primary = data[idx_off : idx_off + idx_sz]
    if hashlib.sha1(primary).digest() != idx_sha:
        raise ValueError("Primary index SHA-1 mismatch.")

    mount, pos = read_fstring(primary, 0)
    cnt, seed, has_ph = struct.unpack_from("<IQI", primary, pos)
    pos += 16
    ph_hashes: Dict[int, int] = {}
    if has_ph:
        ph_off, ph_sz = struct.unpack_from("<QQ", primary, pos)
        ph_sha = primary[pos + 16 : pos + 36]
        pos += 36
        ph_buf = data[ph_off : ph_off + ph_sz]
        if hashlib.sha1(ph_buf).digest() != ph_sha:
            raise ValueError("PathHashIndex SHA-1 mismatch.")
        (ph_cnt,) = struct.unpack_from("<I", ph_buf, 0)
        for i in range(ph_cnt):
            h, loc = struct.unpack_from("<Qi", ph_buf, 4 + i * 12)
            ph_hashes[loc] = h

    (has_fd,) = struct.unpack_from("<I", primary, pos)
    pos += 4
    files: Dict[str, bytes] = {}
    if has_fd:
        fd_off, fd_sz = struct.unpack_from("<QQ", primary, pos)
        fd_sha = primary[pos + 16 : pos + 36]
        pos += 36
        fd_buf = data[fd_off : fd_off + fd_sz]
        if hashlib.sha1(fd_buf).digest() != fd_sha:
            raise ValueError("FullDirectoryIndex SHA-1 mismatch.")
        (esize,) = struct.unpack_from("<I", primary, pos)
        encoded = primary[pos + 4 : pos + 4 + esize]

        dp = 0
        (dcnt,) = struct.unpack_from("<I", fd_buf, dp)
        dp += 4
        for _ in range(dcnt):
            dname, dp = read_fstring(fd_buf, dp)
            (fcnt,) = struct.unpack_from("<I", fd_buf, dp)
            dp += 4
            for _ in range(fcnt):
                fname, dp = read_fstring(fd_buf, dp)
                (loc,) = struct.unpack_from("<i", fd_buf, dp)
                dp += 4
                bits = struct.unpack_from("<I", encoded, loc)[0]
                ep = loc + 4
                off = struct.unpack_from("<I" if bits & (1 << 31) else "<Q", encoded, ep)[0]
                ep += 4 if bits & (1 << 31) else 8
                usz = struct.unpack_from("<I" if bits & (1 << 30) else "<Q", encoded, ep)[0]
                ep += 4 if bits & (1 << 30) else 8
                cm = (bits >> 23) & 0x3F
                if cm != 0:
                    raise ValueError(f"Unsupported compression method {cm} for {fname}")
                payload_start = off + 53
                entry_sha = data[off + 28 : off + 48]
                content = data[payload_start : payload_start + usz]
                if hashlib.sha1(content).digest() != entry_sha:
                    raise ValueError(f"Entry SHA-1 mismatch for {fname}")
                rel = f"{dname}{fname}".lstrip("/")
                files[rel] = content
                if loc in ph_hashes:
                    expected_h = fnv64_ue_path(rel, seed)
                    if ph_hashes[loc] != expected_h:
                        raise ValueError(f"PathHash mismatch for {rel}: {ph_hashes[loc]:x} != {expected_h:x}")

    return {"version": ver, "mount": mount, "seed": seed, "count": cnt, "files": files}


def guard_output_path(path: Path) -> None:
    """Refuse to write anywhere inside a Silver Palace game directory."""
    resolved = str(path.resolve()).lower()
    if "silverpalacelauncher" in resolved or "silver palace\\silverpalace" in resolved:
        raise ValueError(f"Refusing to write inside game directory: {path}")


def build_mod_package(
    target_module: str,
    orig_luac_path: Path,
    out_dir: Path,
    version: str = "0.1.0",
) -> Path:
    guard_output_path(out_dir)
    if not orig_luac_path.is_file():
        raise FileNotFoundError(f"Original module not found: {orig_luac_path}")

    core_lua = (ROOT_DIR / "src" / "SPFirstPerson.lua").read_bytes()
    template = (ROOT_DIR / "src" / "wrapper_template.lua").read_text(encoding="utf-8")
    wrapper_name = target_module.removesuffix(".luac")
    orig_alias = f"SPFP_Orig_{wrapper_name}"
    wrapper_lua = template.replace("SPFP_OrigModule", orig_alias).encode("utf-8")

    pak_files = {
        "SPFirstPerson.luac": core_lua,
        f"{orig_alias}.luac": orig_luac_path.read_bytes(),
        f"{wrapper_name}.luac": wrapper_lua,
    }
    pak_bytes = build_pak_v11(pak_files)

    # Round-trip verify before saving
    parsed = parse_pak_v11(pak_bytes)
    if set(parsed["files"].keys()) != set(pak_files.keys()):
        raise AssertionError("Round-trip file list mismatch.")

    folder = out_dir / "SPFirstPerson"
    folder.mkdir(parents=True, exist_ok=True)
    pak_name = "SPFirstPerson_99_P.pak"
    pak_path = folder / pak_name
    pak_path.write_bytes(pak_bytes)

    mod_meta = json.loads((ROOT_DIR / "mod.json").read_text(encoding="utf-8"))
    mod_meta["Version"] = version
    (folder / "mod.json").write_text(json.dumps(mod_meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    zip_path = out_dir / f"SilverPalace-FirstPerson-Aurora-v{version}.zip"
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.write(pak_path, arcname=f"SPFirstPerson/{pak_name}")
        zf.write(folder / "mod.json", arcname="SPFirstPerson/mod.json")
        readme = ROOT_DIR / "README.md"
        if readme.is_file():
            zf.write(readme, arcname="SPFirstPerson/README.md")

    print(f"[OK] Built pak: {pak_path} ({len(pak_bytes)} bytes)", flush=True)
    print(f"[OK] Built zip: {zip_path} ({zip_path.stat().st_size} bytes)", flush=True)
    return zip_path


def run_self_test(reference_pak: Path | None) -> None:
    sample = {
        "SPFirstPerson.luac": (ROOT_DIR / "src" / "SPFirstPerson.lua").read_bytes(),
        "SPFP_TestWrapper.luac": (ROOT_DIR / "src" / "wrapper_template.lua").read_bytes(),
    }
    built = build_pak_v11(sample)
    parsed = parse_pak_v11(built)
    assert parsed["version"] == 11
    assert parsed["mount"] == DEFAULT_MOUNT
    assert parsed["count"] == 2
    for k, v in sample.items():
        assert parsed["files"][k] == v, f"Content mismatch for {k}"
    print("[PASS] Self-test round-trip OK (v11, SHA-1, PathHash, FullDirectoryIndex)", flush=True)

    if reference_pak and reference_pak.is_file():
        ref_bytes = reference_pak.read_bytes()
        ref_parsed = parse_pak_v11(ref_bytes)
        rebuilt = build_pak_v11(
            ref_parsed["files"],
            mount_point=str(ref_parsed["mount"]),
            path_hash_seed=int(ref_parsed["seed"]),
        )
        same = rebuilt == ref_bytes
        print(
            f"[PASS] Reference parsed: {reference_pak.name} "
            f"(files={ref_parsed['count']}, seed=0x{ref_parsed['seed']:08X}, "
            f"exact_byte_match={same}, ref_len={len(ref_bytes)}, rebuilt_len={len(rebuilt)})",
            flush=True,
        )
        assert same, "Rebuilt reference pak did not match original byte-for-byte."


def main() -> int:
    parser = argparse.ArgumentParser(description="Build SPFirstPerson Aurora pak v11 mod.")
    parser.add_argument("--self-test", action="store_true", help="Verify Pak v11 builder round-trip.")
    parser.add_argument("--verify-against", type=Path, help="Read-only reference pak to prove byte-exact output.")
    parser.add_argument("--target-module", help="Target Lua module name to wrap (without conflict).")
    parser.add_argument("--orig-luac", type=Path, help="Path to unmodified extracted original .luac file.")
    parser.add_argument("--out-dir", type=Path, default=ROOT_DIR / "dist", help="Output directory.")
    parser.add_argument("--version", default="0.1.0", help="Mod version string.")
    args = parser.parse_args()

    if args.self_test or args.verify_against:
        run_self_test(args.verify_against)
        if not args.target_module:
            return 0

    if not args.target_module or not args.orig_luac:
        parser.error("Provide --target-module and --orig-luac (or --self-test).")

    build_mod_package(args.target_module, args.orig_luac, args.out_dir, args.version)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
