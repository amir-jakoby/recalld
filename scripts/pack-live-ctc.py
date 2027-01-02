#!/usr/bin/env python3
"""Offline compiler for the optional live word reader. No downloads or Python app dependencies.

Accept one exact Rivok INT8 model and one vendored ORT version. Check every
converted output's maximum absolute partial sum against the 24-bit float
significand. A different model, operator set or output requires a fresh audit.
"""

import argparse
from collections import Counter
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import tempfile

if not __debug__:
    raise SystemExit("Run without Python optimizations so all model checks are active.")

SOURCE = "c1121cc6470eefe091cfaa72cd72ee5d257f9adde57badb1bbf54297622830d7"
OPTIMIZED = "81b7cc3839e288ac07b78ceabe5e34623d1451bbfd0d63b8045f229e3ff7a737"
OUTPUT = "a8736675cc7b013b66a8c8aa1b177f2a9a829588ac549870a6e9404c67432c25"


# Read just the protobuf wire types present in the hash-pinned ONNX file.
# Preserve field order and unmodified fields byte-for-byte.
def var(data, p):
    x = 0
    for j in range(10):
        if p >= len(data):
            raise ValueError("length")
        v = data[p]
        p += 1
        x |= (v & 127) << (j * 7)
        if v < 128:
            return x, p
    raise ValueError("varint")


def enc(x):
    assert x >= 0
    b = bytearray()
    while x >= 128:
        b.append(128 | (x & 127))
        x >>= 7
    b.append(x)
    return bytes(b)


def read(buf):
    pos = 0
    while pos < len(buf):
        key, pos = var(buf, pos)
        w = key & 7
        tag = key >> 3
        if w == 0:
            v, pos = var(buf, pos)
        else:
            if w == 2:
                n, pos = var(buf, pos)
            else:
                n = {1: 8, 5: 4}[w]
            v = buf[pos : pos + n]
            if len(v) != n:
                raise ValueError("truncated")
            pos += n
        yield tag, w, v


def pack(ts):
    return b"".join(
        enc((i << 3) + w) + (enc(v) if w == 0 else (enc(len(v)) if w == 2 else b"") + v)
        for i, w, v in ts
    )


def allof(ts, k):
    return [v for i, w, v in ts if i == k]


def get(ts, k, d=None):
    return next((v for i, w, v in ts if i == k), d)


def graph():
    data = Path("ctc.opt.onnx").read_bytes()
    model = list(read(data))
    assert pack(model) == data and len(allof(model, 7)) == 1
    g = list(read(get(model, 7)))
    assert pack(g) == get(model, 7)
    nodes = [list(read(s)) for s in allof(g, 1)]
    tensors = [list(read(t)) for t in allof(g, 5)]
    return model, g, nodes, {get(t, 8): t for t in tensors}


domain = b"com.amirjakoby.recalld.ocr"
op = b"BoundedQuantizedDense"


def convert_dense():
    """Keep DynamicQuantizeLinear. Only move the bounded dot product into Accelerate."""
    m, g, ns, ts = graph()
    if any(get(list(read(r)), 1) == domain for r in allof(m, 8)):
        raise ValueError
    new = []
    changes = 0
    bound = 0
    for tag, wire, value in g:
        if tag != 1 or get(list(read(value)), 4) != b"DynamicQuantizeMatMul":
            new.append((tag, wire, value))
            continue
        old = list(read(value))
        assert get(old, 7) == b"com.microsoft" and not allof(old, 5)
        a, b, s, z, bias = allof(old, 1)
        k, n = allof(ts[b], 1)
        assert get(ts[b], 2) == 3 and len(get(ts[b], 9)) == k * n
        assert get(ts[z], 2) == 3 and not allof(ts[z], 1) and get(ts[z], 5) == bytes([0])
        assert get(ts[s], 2) == 1 and not allof(ts[s], 1) and len(get(ts[s], 4)) == 4
        assert get(ts[bias], 2) == 1 and allof(ts[bias], 1) == [n]
        values = memoryview(get(ts[b], 9)).cast("b")
        l1 = max(sum(map(abs, values[j::n])) for j in range(n))
        bound = max(bound, l1 * 255)
        assert bound < 2**24
        name = get(old, 3)
        prefix = b"recalld_live_" + str(changes).encode()
        q, qs, qz = (prefix + t for t in (b"_quant", b"_scale", b"_zero"))
        dq = pack(
            [
                (1, 2, a),
                (2, 2, q),
                (2, 2, qs),
                (2, 2, qz),
                (3, 2, prefix),
                (4, 2, b"DynamicQuantizeLinear"),
            ]
        )
        dense = pack(
            [(1, 2, x) for x in (q, b, qs, qz, s, bias)]
            + [(2, 2, get(old, 2)), (3, 2, name), (4, 2, op), (7, 2, domain)]
        )
        new.extend([(1, 2, dq), (1, 2, dense)])
        changes += 1
    assert changes == 65
    m2 = [(i, w, pack(new) if i == 7 else v) for i, w, v in m] + [
        (8, 2, pack([(1, 2, domain), (2, 0, 1)]))
    ]
    file = Path("ctc.sgemm.onnx")
    file.write_bytes(pack(m2))
    print(file.name, "replacements", changes, "maximum absolute partial sum", bound)


def ordered_norm(node, initializers, counts):
    """Only last-axis float32 normalization with a single output and no pre-add bias."""
    skip = get(node, 4) == b"SkipLayerNormalization"
    attrs = {get(a, 1): a for a in (list(read(v)) for v in allof(node, 5))}
    if skip:
        assert get(node, 7) == b"com.microsoft" and set(attrs) == {b"epsilon"}
        x, residual, scale, bias = allof(node, 1)
        inputs = (x, scale, bias, residual)
    else:
        assert not get(node, 7) and set(attrs) == {b"epsilon", b"axis", b"stash_type"}
        assert get(attrs[b"axis"], 3) == 2 and get(attrs[b"stash_type"], 3) == 1
        x, scale, bias = inputs = allof(node, 1)
    assert len(allof(node, 2)) == 1 and get(node, 2)
    assert get(initializers[scale], 2) == get(initializers[bias], 2) == 1
    assert allof(initializers[scale], 1) == allof(initializers[bias], 1) in ([128], [256], [384])
    eps = attrs[b"epsilon"]
    counts[skip, get(eps, 2)] += 1
    return pack(
        [(1, 2, v) for v in inputs]
        + [(2, 2, get(node, 2)), (3, 2, get(node, 3)), (4, 2, b"OrderedLayerNorm"), (5, 2, pack(eps)), (7, 2, domain)]
    )


def convert_convolutions():
    """Transpose only the eight grouped and two downsampling convolutions."""
    model = list(read(Path("ctc.sgemm.onnx").read_bytes()))
    g = list(read(get(model, 7)))
    initializers = {get(t, 8): t for t in map(lambda b: list(read(b)), allof(g, 5))}
    new = {}
    use = Counter()
    for raw in allof(g, 1):
        use.update(allof(list(read(raw)), 1))
    nchange = 0
    norms = Counter()
    bound = 0
    out = []
    for t, wire, value in g:
        if t != 1:
            out.append((t, wire, value))
            continue
        op = list(read(value))
        if get(op, 4) in (b"LayerNormalization", b"SkipLayerNormalization"):
            out.append((1, 2, ordered_norm(op, initializers, norms)))
            continue
        if get(op, 4) != b"ConvInteger":
            out.append((t, wire, value))
            continue
        x, w, z, wz = allof(op, 1)
        ww = initializers[w]
        oc, ic, kh, kw = allof(ww, 1)
        attrs = {
            get(a, 1): allof(a, 8) or get(a, 3) or get(a, 4)
            for a in map(lambda s: list(read(s)), allof(op, 5))
        }
        kind = (
            "g"
            if (oc in (128, 256) and ic == 32 and kh == kw == 5)
            else "s" if (kh == kw == 3 and oc in (256, 384)) else "-"
        )
        if kind == "-":
            out.append((t, wire, value))
            continue
        group = attrs[b"group"]
        assert kh == kw and kw in (3, 5) and attrs[b"kernel_shape"] == [kh, kw]
        assert (
            attrs[b"dilations"] == [1, 1]
            and attrs[b"auto_pad"] == b"NOTSET"
            and attrs[b"pads"] == [kw // 2] * 4
        )
        assert (kind == "g" and attrs[b"strides"] == [1, 1] and group == oc // 32 and ic == 32) or (
            kind == "s" and attrs[b"strides"] == [2, 1] and group == 1 and ic in (128, 256)
        )
        assert len(attrs) == 6 and use[w] == 1 and w not in new
        assert (
            not allof(initializers[wz], 1)
            and get(initializers[wz], 5) == bytes([0])
            and get(initializers[wz], 2) == 3
        )
        weights = get(ww, 9)
        sz = ic * kh * kw
        assert len(weights) == oc * sz and get(ww, 2) == 3
        vals = memoryview(weights).cast("b")
        bound = max(bound, max(sum(map(abs, vals[j * sz : (j + 1) * sz])) * 255 for j in range(oc)))
        assert bound < 2**24
        m = oc // group
        # Each group now multiplies [filter y,output channel] by [input channel,filter x].
        transformed = bytearray()
        for grp in range(group):
            for y in range(kh):
                for j in range(m):
                    base = (grp * m + j) * sz + y * kw
                    for channel in range(ic):
                        left = base + channel * kh * kw
                        transformed.extend(weights[left : left + kw])
        assert len(transformed) == len(weights)
        new[w] = pack(
            [(1, 0, group), (1, 0, kh * m), (1, 0, kw * ic)]
            + [(a, b, bytes(transformed) if a == 9 else v) for a, b, v in ww if a != 1]
        )
        node = pack(
            [(1, 2, v) for v in (x, w, z)]
            + [(2, 2, get(op, 2)), (3, 2, get(op, 3)), (4, 2, b"BoundedQuantizedConv"), (7, 2, domain)]
        )
        out.append((1, 2, node))
        nchange += 1
    assert nchange == 10
    small, large = struct.pack("<f", 1e-6), struct.pack("<f", 1e-5)
    assert norms == {(True, small): 29, (False, small): 8, (False, large): 6}
    g2 = [(a, b, new.get(get(list(read(v)), 8), v) if a == 5 else v) for a, b, v in out]
    modelbytes = pack([(i, w, pack(g2) if i == 7 else v) for i, w, v in model])
    path = Path("ctc.live.onnx")
    path.write_bytes(modelbytes)
    print(path.name, "replacements", nchange, "maximum absolute partial sum", bound)


def checked(file, expected):
    data = file.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError("Unexpected SHA-256 for " + file.name)
    return data


def main():
    if not __debug__:
        raise RuntimeError("Run without -O to enforce the conversion checks")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    output = args.output.absolute()
    if output.exists():
        raise FileExistsError(output)
    root = Path(__file__).resolve().parent
    vendor = root.parent / "Vendor/onnxruntime.xcframework/macos-arm64"
    source = checked(args.source, SOURCE)
    previous = Path.cwd()
    with tempfile.TemporaryDirectory(prefix="live-ctc-") as scratch:
        try:
            os.chdir(scratch)
            Path("source.onnx").write_bytes(source)
            subprocess.run(
                [
                    "swiftc",
                    "-I",
                    vendor / "Headers",
                    "-L",
                    vendor,
                    "-lonnxruntime.1",
                    "-Xlinker",
                    "-rpath",
                    "-Xlinker",
                    vendor,
                    root / "export-live-ctc.swift",
                    "-o",
                    "export",
                ],
                check=True,
            )
            subprocess.run(["./export", "source.onnx"], check=True)
            checked(Path("ctc.opt.onnx"), OPTIMIZED)
            convert_dense()
            convert_convolutions()
            blob = checked(Path("ctc.live.onnx"), OUTPUT)
            with output.open("xb") as file:
                file.write(blob)
            print(OUTPUT, output)
        finally:
            os.chdir(previous)


if __name__ == "__main__":
    main()
