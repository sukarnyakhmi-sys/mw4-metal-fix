#!/usr/bin/env python3
"""
MW4 Apple Silicon Metal 4 — Universal On-the-Fly AIR Shader Patcher
===================================================================
Lossless native Apple AIR bitcode patcher for Call of Duty: Modern Warfare 4 (SP26)
running under CrossOver / D3DMetal 4 on Apple Silicon (M3 / M4 / M5).

Pipeline:
  1. Extract LLVM bitcode from the original Metal library (MTLB) container.
  2. Disassemble via Apple's native `metal-opt -S` (0-diff typed-pointer round-trip).
  3. Apply targeted IEEE-754 finite guards / AGX17 workaround depending on mode:
       - e059_lightvol   : Remove `!"early_fragment_tests"` from fragment shaders using
                           `@air.write_texture_3d` (fixes Apple M5 / AGX17 missing
                           flashlight & indoor spotlight tile-culling bug).
       - e078_fog_comp   : Independently sanitize volumetric & raymarched fog layers
                           before combining (prevents `fast_saturate(NaN) -> 0.0` black
                           blocks in sky/fog) + guard final `retSvTarget0` RGB output.
       - vol_accum       : Signed-safe NaN/Inf guard on fdiv/sqrt/rsqrt/log2/acos,
                           v4f32 texture reads, and v4f32 texture writes.
       - vol_scatter     : Zero-overhead output-only guard on RGB9E5 HDR bit-packing
                           (`[0.0, 65408.0] -> 0.0` before bitcast) and 3D texture writes.
       - sky_fog         : Signed-safe NaN/Inf guard for sky raymarching / moment fog /
                           lowpass shaders (preserves negative finite values).
       - deferred_effect : Zero-overhead output-only guard on 2D/2D-array texture writes
                           for `cs_deferred_effect_lighting_*` (explosions/fire/smoke).
  4. Reassemble via Apple's native `air-as`.
  5. Repack into the original MTLB container preserving HDYN, RLST, UUID, and metadata.
  6. Verify sections with `metal-readobj --all` and atomically move into place.
"""

import hashlib
import os
import re
import struct
import subprocess
import sys
import tempfile


def find_metal_bin() -> str:
    env_bin = os.environ.get("MW4_METAL_BIN", "").strip()
    if env_bin and os.path.isfile(os.path.join(env_bin, "metal-opt")):
        return env_bin
    try:
        metal_path = subprocess.check_output(
            ["/usr/bin/xcrun", "--find", "metal"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
        if metal_path:
            d = os.path.dirname(metal_path)
            if os.path.isfile(os.path.join(d, "metal-opt")):
                return d
    except Exception:
        pass
    raise RuntimeError(
        "Apple Metal toolchain (metal-opt / air-as) not found. "
        "Install Xcode or run: xcodebuild -downloadComponent MetalToolchain"
    )


def extract_bc_from_mtlb(mtlb_bytes: bytes) -> bytes:
    idx = mtlb_bytes.find(b"\xde\xc0\x17\x0b")
    if idx < 0:
        raise ValueError("No 0x0B17C0DE bitcode wrapper found in MTLB")
    magic, ver, off, sz, cpu = struct.unpack_from("<5I", mtlb_bytes, idx)
    return mtlb_bytes[idx + off : idx + off + sz]


def repack_mtlb(orig_mtlb: bytes, new_air: bytes) -> bytes:
    if new_air[:4] == b"\xde\xc0\x17\x0b":
        _, _, woff_in, wsz_in, _ = struct.unpack_from("<5I", new_air, 0)
        new_bc = new_air[woff_in : woff_in + wsz_in]
    else:
        new_bc = new_air
    if new_bc[:4] != b"BC\xc0\xde":
        raise ValueError(f"Expected raw LLVM bitcode magic, got {new_bc[:4].hex()}")

    mod_off = struct.unpack_from("<Q", orig_mtlb, 0x48)[0]
    old_mod_sz = struct.unpack_from("<Q", orig_mtlb, 0x50)[0]
    magic, ver, woff, wsz, cpu = struct.unpack_from("<5I", orig_mtlb, mod_off)
    if magic != 0x0B17C0DE or woff != 0x14:
        raise ValueError("Unexpected MTLB bitcode wrapper header")

    wrapped = struct.pack("<5I", magic, ver, woff, len(new_bc), cpu) + new_bc
    pad_len = (-len(wrapped)) % 16
    new_mod_blob = wrapped + (b"\x00" * pad_len)
    new_mod_sz = len(new_mod_blob)
    delta = new_mod_sz - old_mod_sz

    prefix = bytearray(orig_mtlb[:mod_off])
    suffix = orig_mtlb[mod_off + old_mod_sz :]

    new_file_sz = len(prefix) + new_mod_sz + len(suffix)
    struct.pack_into("<Q", prefix, 0x10, new_file_sz)
    struct.pack_into("<Q", prefix, 0x50, new_mod_sz)

    fl_off = struct.unpack_from("<Q", prefix, 0x18)[0]
    nfuncs = struct.unpack_from("<I", prefix, fl_off)[0]
    if nfuncs != 1:
        raise ValueError(f"Expected single-function MTLB, got {nfuncs}")
    fsize = struct.unpack_from("<I", prefix, fl_off + 4)[0]
    p = fl_off + 8
    found_hash = False
    found_mdsz = False
    while p < fl_off + 4 + fsize:
        tag = bytes(prefix[p : p + 4])
        if tag == b"ENDT":
            p += 4
            break
        sz = struct.unpack_from("<H", prefix, p + 4)[0]
        if tag == b"HASH" and sz == 32:
            prefix[p + 6 : p + 6 + 32] = hashlib.sha256(new_mod_blob).digest()
            found_hash = True
        elif tag == b"MDSZ" and sz == 8:
            struct.pack_into("<Q", prefix, p + 6, new_mod_sz)
            found_mdsz = True
        p += 6 + sz
    if not (found_hash and found_mdsz):
        raise ValueError("Missing HASH or MDSZ tag in MTLB FUNCTION_LIST")

    pm_off = struct.unpack_from("<Q", prefix, 0x28)[0]
    while p < pm_off:
        tag = bytes(prefix[p : p + 4])
        if tag == b"ENDT":
            p += 4
            continue
        sz = struct.unpack_from("<H", prefix, p + 4)[0]
        if tag in (b"HDYN", b"RLST") and sz == 16:
            old_off, sec_sz = struct.unpack_from("<QQ", prefix, p + 6)
            struct.pack_into("<QQ", prefix, p + 6, old_off + delta, sec_sz)
        p += 6 + sz

    return bytes(prefix) + new_mod_blob + suffix


def san_f32(var_in: str, tag: str, min_val: str, max_val: str, fallback: str) -> tuple[str, str]:
    """Strict IEEE-754 ordered finite range check (rejects NaN and ±Inf)."""
    code = (
        f"  %{tag}_ge = fcmp oge float {var_in}, {min_val}\n"
        f"  %{tag}_le = fcmp ole float {var_in}, {max_val}\n"
        f"  %{tag}_ok = and i1 %{tag}_ge, %{tag}_le\n"
        f"  %{tag}_s = select i1 %{tag}_ok, float {var_in}, float {fallback}\n"
    )
    return code, f"%{tag}_s"


def san_v4_inline(
    vec_var: str,
    tag: str,
    min_v: str,
    max_rgb: str,
    fb_rgb: str,
    max_a: str,
    fb_a: str,
    out_name: str | None = None,
) -> tuple[str, str]:
    lines = []
    out_vars = []
    for lane, (mx, fb) in enumerate(
        [(max_rgb, fb_rgb), (max_rgb, fb_rgb), (max_rgb, fb_rgb), (max_a, fb_a)]
    ):
        ex = f"%{tag}_e{lane}"
        lines.append(f"  {ex} = extractelement <4 x float> {vec_var}, i64 {lane}\n")
        c, sv = san_f32(ex, f"{tag}_c{lane}", min_v, mx, fb)
        lines.append(c)
        out_vars.append(sv)
    final_v = out_name if out_name else f"%{tag}_v3"
    lines.append(f"  %{tag}_v0 = insertelement <4 x float> undef, float {out_vars[0]}, i64 0\n")
    lines.append(f"  %{tag}_v1 = insertelement <4 x float> %{tag}_v0, float {out_vars[1]}, i64 1\n")
    lines.append(f"  %{tag}_v2 = insertelement <4 x float> %{tag}_v1, float {out_vars[2]}, i64 2\n")
    lines.append(f"  {final_v} = insertelement <4 x float> %{tag}_v2, float {out_vars[3]}, i64 3\n")
    return "".join(lines), final_v


def sanitize_all_fdivs(ll_text: str, tag: str) -> tuple[str, int]:
    """Kill NaN/±Inf on scalar fdiv, sqrt, rsqrt, log2, acos while preserving finite signed values."""
    pat_op = re.compile(
        r"^(  (%\d+) = (?:fdiv [^\n]+|call [^\n]+ @air\.(?:fast_)?(?:sqrt|rsqrt|log2|acos)\.f32\([^\n]+\)))$",
        re.M,
    )
    dcnt = [0]

    def sub_op(m):
        dcnt[0] += 1
        full, res_v = m.group(1), m.group(2)
        raw_v = f"%mw4_{tag}_opraw_{dcnt[0]}"
        new_line = full.replace(f"  {res_v} = ", f"  {raw_v} = ", 1)
        c, sv = san_f32(raw_v, f"mw4_{tag}_op_{dcnt[0]}", "-6.500000e+04", "6.500000e+04", "0.000000e+00")
        c = c.replace(f"  {sv} = select", f"  {res_v} = select", 1)
        return new_line + "\n" + c.rstrip("\n")

    return pat_op.sub(sub_op, ll_text), dcnt[0]


def patch_e059_lightvol(ll_text: str, tag: str) -> str:
    """Fix AGX17 (Apple M5) Metal bug where `early_fragment_tests` silently drops `write_texture_3d`."""
    if "@air.write_texture_3d" not in ll_text:
        raise ValueError("Not a write_texture_3d fragment shader")
    target = ', !"early_fragment_tests"'
    if target not in ll_text:
        raise ValueError('No !"early_fragment_tests" attribute found')
    return ll_text.replace(target, "", 1)


def patch_sky_fog_generic(ll_text: str, tag: str) -> str:
    """Signed-preserving NaN/Inf sanitizer for sky/volumetric raymarching & moment fog compute shaders."""
    ll_text, dcnt = sanitize_all_fdivs(ll_text, tag)

    pat_r = re.compile(
        r"(  (%\d+) = call \{ <4 x float>, i8 \} @air\.(?:read|sample)_texture_[a-z0-9_]+\.v4f32\([^\n]+\)\n"
        r"  (%\d+) = extractvalue \{ <4 x float>, i8 \} \2, 0\n)"
    )
    rcnt = [0]

    def sub_r(m):
        rcnt[0] += 1
        full, ext_v = m.group(1), m.group(3)
        raw_v = f"%mw4_{tag}_rraw_{rcnt[0]}"
        new_head = full.replace(f"  {ext_v} = extractvalue", f"  {raw_v} = extractvalue", 1)
        code, _ = san_v4_inline(
            raw_v,
            f"mw4_{tag}_r_{rcnt[0]}",
            "-6.500000e+04",
            "6.500000e+04",
            "0.000000e+00",
            "6.500000e+04",
            "0.000000e+00",
            out_name=ext_v,
        )
        return new_head + code

    ll_text = pat_r.sub(sub_r, ll_text)

    pat_w = re.compile(
        r"^(  call void @air\.write_texture_[a-z0-9_]+\.v4f32\([^\n]+, <4 x float> (%\d+), i32 0, i32 3\))$",
        re.M,
    )
    wcnt = [0]

    def sub_w(m):
        wcnt[0] += 1
        full, vec = m.group(1), m.group(2)
        code, svec = san_v4_inline(
            vec,
            f"mw4_{tag}_w_{wcnt[0]}",
            "-6.500000e+04",
            "6.500000e+04",
            "0.000000e+00",
            "6.500000e+04",
            "0.000000e+00",
        )
        return code + full.replace(f"<4 x float> {vec}", f"<4 x float> {svec}")

    ll_text = pat_w.sub(sub_w, ll_text)
    if dcnt == 0 and rcnt[0] == 0 and wcnt[0] == 0:
        raise ValueError("No sanitizable ops found in sky_fog/vol_accum shader")
    return ll_text


def patch_e078_fog_comp(ll_text: str, tag: str) -> str:
    """
    Fog composite fragment shader sanitizer:
      - Independently guards volumetric & raymarched fog transmittance/scattering
        before merging (prevents `fast_saturate(NaN) -> 0.0` black squares).
      - Guards final `retSvTarget0` RGB output.
    """
    patched_any = False

    pat_fog = re.compile(
        r"(  (%\d+) = fmul [^\n]+ float (%\d+), (%\d+)\n"
        r"  (%\d+) = fmul [^\n]+ float (%\d+), (%\d+)\n"
        r"  (%\d+) = fmul [^\n]+ float (%\d+), (%\d+)\n"
        r"  (%\d+) = fmul [^\n]+ float \3, (%\d+)\n"
        r"  (%\d+) = fmul [^\n]+ float \6, (%\d+)\n"
        r"  (%\d+) = fmul [^\n]+ float \9, (%\d+)\n"
        r"  (%\d+) = fadd [^\n]+ float (%\d+), \11\n"
        r"  (%\d+) = fadd [^\n]+ float (%\d+), \13\n"
        r"  (%\d+) = fadd [^\n]+ float (%\d+), \15\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_saturate\.f32\(float \2\)\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_saturate\.f32\(float \5\)\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_saturate\.f32\(float \8\))"
    )
    matches = list(pat_fog.finditer(ll_text))
    if len(matches) == 1:
        m = matches[0]
        vt = [m.group(3), m.group(6), m.group(9)]
        rt = [m.group(4), m.group(7), m.group(10)]
        rs = [m.group(12), m.group(14), m.group(16)]
        vs = [m.group(18), m.group(20), m.group(22)]
        sr_out = [m.group(17), m.group(19), m.group(21)]
        tr_out = [m.group(2), m.group(5), m.group(8)]

        pre = []
        vt_s, rt_s, rs_s, vs_s = [], [], [], []
        for k in range(3):
            c, v = san_f32(vt[k], f"mw4_{tag}_vt{k}", "0.000000e+00", "1.000000e+06", "1.000000e+00")
            pre.append(c); vt_s.append(v)
            c, v = san_f32(rt[k], f"mw4_{tag}_rt{k}", "0.000000e+00", "1.000000e+06", "1.000000e+00")
            pre.append(c); rt_s.append(v)
            c, v = san_f32(rs[k], f"mw4_{tag}_rs{k}", "0.000000e+00", "6.500000e+04", "0.000000e+00")
            pre.append(c); rs_s.append(v)
            c, v = san_f32(vs[k], f"mw4_{tag}_vs{k}", "0.000000e+00", "6.500000e+04", "0.000000e+00")
            pre.append(c); vs_s.append(v)

        lines = m.group(1).splitlines()
        for k in range(3):
            lines[k] = lines[k].replace(f"float {vt[k]}, {rt[k]}", f"float {vt_s[k]}, {rt_s[k]}", 1)
            lines[3 + k] = lines[3 + k].replace(f"float {vt[k]}, {rs[k]}", f"float {vt_s[k]}, {rs_s[k]}", 1)
            lines[6 + k] = lines[6 + k].replace(f"float {vs[k]}, ", f"float {vs_s[k]}, ", 1)

        new_body = list(lines[:6])
        for k in range(3):
            raw = f"%mw4_{tag}_sraw_{k}"
            new_body.append(lines[6 + k].replace(f"  {sr_out[k]} = fadd", f"  {raw} = fadd", 1))
            c, sv = san_f32(raw, f"mw4_{tag}_sc_{k}", "0.000000e+00", "6.500000e+04", "0.000000e+00")
            c = c.replace(f"  {sv} = select", f"  {sr_out[k]} = select", 1)
            new_body.append(c.rstrip("\n"))
        for k in range(3):
            c, st = san_f32(tr_out[k], f"mw4_{tag}_tr_{k}", "0.000000e+00", "1.000000e+06", "1.000000e+00")
            new_body.append(c.rstrip("\n"))
            new_body.append(lines[9 + k].replace(f"(float {tr_out[k]})", f"(float {st})", 1))

        ll_text = ll_text[: m.start()] + "".join(pre) + "\n".join(new_body) + ll_text[m.end() :]
        patched_any = True

    # Guard final retSvTarget0 RGB stores
    pat_ret = re.compile(
        r"(  %retSvTarget0 = getelementptr inbounds %ret_ps_main_ty, %ret_ps_main_ty\* (%\d+), i64 0, i32 0, i64 0\n"
        r"  store float (%\d+), float\* %retSvTarget0, align 16\n"
        r"  (%\d+) = getelementptr inbounds %ret_ps_main_ty, %ret_ps_main_ty\* \2, i64 0, i32 0, i64 1\n"
        r"  store float (%\d+), float\* \4, align 4\n"
        r"  (%\d+) = getelementptr inbounds %ret_ps_main_ty, %ret_ps_main_ty\* \2, i64 0, i32 0, i64 2\n"
        r"  store float (%\d+), float\* \6, align 8)"
    )
    rm = list(pat_ret.finditer(ll_text))
    if len(rm) == 1:
        r = rm[0]
        r0, r1, r2 = r.group(3), r.group(5), r.group(7)
        c0, s0 = san_f32(r0, f"mw4_{tag}_or0", "0.000000e+00", "6.500000e+04", "0.000000e+00")
        c1, s1 = san_f32(r1, f"mw4_{tag}_or1", "0.000000e+00", "6.500000e+04", "0.000000e+00")
        c2, s2 = san_f32(r2, f"mw4_{tag}_or2", "0.000000e+00", "6.500000e+04", "0.000000e+00")
        repl = r.group(1)
        repl = repl.replace(f"store float {r0}, float* %retSvTarget0", f"store float {s0}, float* %retSvTarget0", 1)
        repl = repl.replace(f"store float {r1}, float* {r.group(4)}", f"store float {s1}, float* {r.group(4)}", 1)
        repl = repl.replace(f"store float {r2}, float* {r.group(6)}", f"store float {s2}, float* {r.group(6)}", 1)
        ll_text = ll_text[: r.start()] + c0 + c1 + c2 + repl + ll_text[r.end() :]
        patched_any = True

    if not patched_any:
        raise ValueError("Fog composite pattern not found in shader")
    return ll_text


def patch_vol_scatter(ll_text: str, tag: str) -> str:
    """
    Zero-overhead output-only NaN/Inf guard for cs_volumetric_forwardplus_scatter_*:
      1. Guards RGB9E5 HDR packing inputs (`[0.0, 65408.0] -> 0.0` before bitcast)
         preserving strict sequential LLVM numeric SSA IDs.
      2. Guards all SSA `write_texture_3d.v4f32` outputs.
    """
    pat_rgb9e5 = re.compile(
        r"(  (%\d+) = call [^\n]+ @air\.fast_fmax\.f32\(float (%\d+), float 0\.000000e\+00\)\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_fmax\.f32\(float (%\d+), float 0\.000000e\+00\)\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_fmax\.f32\(float (%\d+), float 0\.000000e\+00\)\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_fmin\.f32\(float \2, float 6\.540800e\+04\)\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_fmin\.f32\(float \4, float 6\.540800e\+04\)\n"
        r"  (%\d+) = call [^\n]+ @air\.fast_fmin\.f32\(float \6, float 6\.540800e\+04\))"
    )
    rcnt = [0]

    def sub_rgb9e5(m):
        rcnt[0] += 1
        idx = rcnt[0]
        mid_vars = [m.group(2), m.group(4), m.group(6)]
        in_vars = [m.group(3), m.group(5), m.group(7)]
        fmin_lines = m.group(1).splitlines()[3:]
        pre = []
        for k in range(3):
            c, sv = san_f32(in_vars[k], f"mw4_{tag}_e5_{idx}_{k}", "0.000000e+00", "6.540800e+04", "0.000000e+00")
            c = c.replace(f"  {sv} = select", f"  {mid_vars[k]} = select", 1)
            pre.append(c)
        return "".join(pre) + "\n".join(fmin_lines)

    ll_text = pat_rgb9e5.sub(sub_rgb9e5, ll_text)

    pat_w = re.compile(
        r"^(  call void @air\.write_texture_3d\.v4f32\([^\n]+, <4 x float> (%\d+), i32 0, i32 3\))$",
        re.M,
    )
    wcnt = [0]

    def sub_w(m):
        wcnt[0] += 1
        full, vec = m.group(1), m.group(2)
        code, svec = san_v4_inline(
            vec,
            f"mw4_{tag}_w_{wcnt[0]}",
            "-6.500000e+04",
            "6.500000e+04",
            "0.000000e+00",
            "6.500000e+04",
            "0.000000e+00",
        )
        return code + full.replace(f"<4 x float> {vec}", f"<4 x float> {svec}")

    ll_text = pat_w.sub(sub_w, ll_text)
    if rcnt[0] == 0 and wcnt[0] == 0:
        raise ValueError("No RGB9E5 or write_texture_3d.v4f32 ops found in vol_scatter shader")
    return ll_text


def patch_deferred_effect(ll_text: str, tag: str) -> str:
    """Zero-overhead output-only NaN/Inf guard for cs_deferred_effect_lighting_*."""
    pat_w = re.compile(
        r"^(  call void @air\.write_texture_2d(?:_array)?\.v4f32\([^\n]+, <4 x float> (%\d+), i32 0, i32 3\))$",
        re.M,
    )
    wcnt = [0]

    def sub_w(m):
        wcnt[0] += 1
        full, vec = m.group(1), m.group(2)
        code, svec = san_v4_inline(
            vec,
            f"mw4_{tag}_w_{wcnt[0]}",
            "-6.500000e+04",
            "6.500000e+04",
            "0.000000e+00",
            "6.500000e+04",
            "0.000000e+00",
        )
        return code + full.replace(f"<4 x float> {vec}", f"<4 x float> {svec}")

    ll_text = pat_w.sub(sub_w, ll_text)
    if wcnt[0] == 0:
        raise ValueError("No write_texture_2d(_array).v4f32 ops found in deferred_effect shader")
    return ll_text


MODES = {
    "e059_lightvol": patch_e059_lightvol,
    "e078_fog_comp": patch_e078_fog_comp,
    "vol_accum": patch_sky_fog_generic,
    "vol_scatter": patch_vol_scatter,
    "sky_fog": patch_sky_fog_generic,
    "deferred_effect": patch_deferred_effect,
}


def patch_file(in_path: str, out_path: str, mode: str) -> None:
    if mode not in MODES:
        raise ValueError(f"Unknown mode: {mode}")
    metal_bin = find_metal_bin()
    metal_opt = os.path.join(metal_bin, "metal-opt")
    air_as = os.path.join(metal_bin, "air-as")
    metal_readobj = os.path.join(metal_bin, "metal-readobj")

    orig_mtlb = open(in_path, "rb").read()
    bc = extract_bc_from_mtlb(orig_mtlb)

    with tempfile.TemporaryDirectory(prefix="mw4_jit_") as tmpd:
        bc_p = os.path.join(tmpd, "orig.bc")
        ll_in = os.path.join(tmpd, "orig.ll")
        ll_out = os.path.join(tmpd, "patched.ll")
        air_out = os.path.join(tmpd, "patched.air")
        mtlb_tmp = out_path + f".tmp.{os.getpid()}"

        open(bc_p, "wb").write(bc)
        subprocess.check_call([metal_opt, "-S", bc_p, "-o", ll_in], stderr=subprocess.DEVNULL)
        ll_text = open(ll_in, "r", encoding="utf-8", errors="strict").read()

        patched_ll = MODES[mode](ll_text, mode)
        open(ll_out, "w", encoding="utf-8").write(patched_ll)

        subprocess.check_call([air_as, ll_out, "-o", air_out], stderr=subprocess.DEVNULL)
        new_air = open(air_out, "rb").read()
        repacked = repack_mtlb(orig_mtlb, new_air)

        os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
        open(mtlb_tmp, "wb").write(repacked)
        ro = subprocess.check_output([metal_readobj, "--all", mtlb_tmp], text=True, stderr=subprocess.DEVNULL)
        if "REFLECTION_LIST" not in ro or "DYNAMIC_HEADER" not in ro:
            os.unlink(mtlb_tmp)
            raise RuntimeError("Repacked MTLB failed reflection/dynamic header validation")
        os.replace(mtlb_tmp, out_path)


def main() -> int:
    if len(sys.argv) != 4:
        sys.stderr.write("Usage: mw4_patch_shader.py <in.metallib> <out.metallib> <mode>\n")
        return 2
    try:
        patch_file(sys.argv[1], sys.argv[2], sys.argv[3])
        return 0
    except Exception as exc:
        sys.stderr.write(f"[mw4_patch_shader] {sys.argv[3]} failed: {exc}\n")
        return 1


if __name__ == "__main__":
    sys.exit(main())
