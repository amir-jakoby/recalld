#!/usr/bin/env python3
"""Offline compiler for optional Recalld Bekko multilingual embedding packs.

Compiles a local HuggingFace snapshot of `hotchpotch/bekko-embedding-v1-a8m`
or `hotchpotch/bekko-embedding-v1-a25m` (MIT licensed) into a verified,
mmap-ready RecalldEmbed pack directory containing:
  - `bekko.bpe`
  - `bekko-<variant>.weights`
  - `manifest.json`
  - `LICENSE` (if present in the snapshot directory)

This script runs strictly offline during pack publishing; Recalld itself never
executes Python or connects to the network.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import struct
import sys
from pathlib import Path

import ml_dtypes  # noqa: F401 - registers numpy bfloat16 dtype for safetensors
import numpy as np
from safetensors import safe_open

BPE_MAGIC = 0x31455042  # "BPE1"
WEIGHTS_MAGIC = 0x324B424D  # "MBK2"

VARIANT_SPECS = {
    "a8m": {
        "layers": 4,
        "weights_filename": "bekko-a8m.weights",
        "expected_weights_bytes": 130_012_736,
        "default_generation": "bekko_a8m_v1",
    },
    "a25m": {
        "layers": 13,
        "weights_filename": "bekko-a25m.weights",
        "expected_weights_bytes": 199_049_792,
        "default_generation": "bekko_a25m_v1",
    },
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def compile_bpe(tokenizer_path: Path, out_path: Path) -> tuple[int, str]:
    raw = json.loads(tokenizer_path.read_bytes())
    model = raw["model"]
    vocab = model["vocab"]
    if model.get("type") != "BPE" or len(vocab) != 256_000:
        raise ValueError(f"Unsupported tokenizer model: type={model.get('type')} vocab={len(vocab)}")
    if not model.get("byte_fallback") or model.get("ignore_merges"):
        raise ValueError("Tokenizer must have byte_fallback=True and ignore_merges=False")
    for b in range(256):
        if b == 9:
            if vocab.get("\t") != 226:
                raise ValueError("Unexpected tab byte fallback ID")
        elif vocab.get(f"<0x{b:02X}>") != b + 217:
            raise ValueError(f"Unexpected byte fallback ID for 0x{b:02X}")

    page = np.zeros(0x1100, dtype="<u4")
    singles = [np.zeros(256, dtype="<u4")]
    for piece, idx in vocab.items():
        if len(piece) != 1:
            continue
        cp = ord(piece)
        hi = cp >> 8
        if page[hi] == 0:
            page[hi] = len(singles)
            singles.append(np.zeros(256, dtype="<u4"))
        singles[page[hi]][cp & 255] = idx + 1

    pairs = sorted((vocab[a], vocab[b], rank, vocab[a + b]) for rank, (a, b) in enumerate(model["merges"]))
    for prev, curr in zip(pairs, pairs[1:]):
        if prev[:2] == curr[:2]:
            raise ValueError(f"Duplicate BPE merge pair: {prev[:2]}")

    arr = np.array(pairs, dtype="<u4")
    edges = np.searchsorted(arr[:, 0], np.arange(len(vocab) + 1)).astype("<u4")
    added = []
    for tok in raw.get("added_tokens", []):
        if tok.get("normalized") or tok.get("single_word") or tok.get("rstrip"):
            raise ValueError(f"Unsupported added_token flags: {tok}")
        added.append({"id": tok["id"], "scalars": [ord(c) for c in tok["content"]], "left": bool(tok["lstrip"])})
    special = json.dumps(added, separators=(",", ":")).encode("utf-8")

    tmp = out_path.with_suffix(".bpe.tmp")
    with tmp.open("wb") as f:
        f.write(
            struct.pack(
                "<8I",
                BPE_MAGIC,
                len(vocab),
                len(pairs),
                len(singles),
                len(special),
                vocab["\u2581"],
                217,
                0,
            )
        )
        f.write(page.tobytes())
        f.write(np.array(singles, dtype="<u4").tobytes())
        f.write(edges.tobytes())
        f.write(arr[:, 1:].tobytes())
        f.write(special)
    tmp.replace(out_path)
    return out_path.stat().st_size, sha256_file(out_path)


def compile_weights(safetensors_path: Path, variant: str, out_path: Path) -> tuple[int, str]:
    spec = VARIANT_SPECS[variant]
    layers = spec["layers"]
    tmp = out_path.with_suffix(".weights.tmp")
    with safe_open(str(safetensors_path), framework="numpy") as src, tmp.open("wb") as f:
        f.write(struct.pack("<16I", WEIGHTS_MAGIC, 1, 256_000, 384, 6, 1152, layers, 64, *([0] * 8)))
        scales = []
        tok_slice = src.get_slice("embeddings.tok_embeddings.weight")
        for start in range(0, 256_000, 4096):
            end = min(start + 4096, 256_000)
            chunk = tok_slice[start:end].astype("f4")
            row_scale = np.maximum(np.max(np.abs(chunk), axis=1), 1e-20) / 127.0
            scales.append(row_scale)
            f.write(np.rint(chunk / row_scale[:, None]).clip(-127, 127).astype("i1").tobytes())
        f.write(np.concatenate(scales).astype("<f4").tobytes())

        def put(name: str) -> None:
            tensor = src.get_tensor(name).astype("<f4")
            if not np.all(np.isfinite(tensor)):
                raise ValueError(f"Non-finite weights in {name}")
            f.write(tensor.T.tobytes())

        put("embeddings.norm.weight")
        for layer_idx in range(layers):
            prefix = f"layers.{layer_idx}."
            if layer_idx > 0:
                put(prefix + "attn_norm.weight")
            for suffix in ("attn.Wqkv", "attn.Wo", "mlp_norm", "mlp.Wi", "mlp.Wo"):
                put(prefix + suffix + ".weight")
        put("final_norm.weight")

    size = tmp.stat().st_size
    if size != spec["expected_weights_bytes"]:
        tmp.unlink(missing_ok=True)
        raise ValueError(f"Weights size mismatch: got {size}, expected {spec['expected_weights_bytes']}")
    tmp.replace(out_path)
    return size, sha256_file(out_path)


def main() -> int:
    parser = argparse.ArgumentParser(description="Compile a local Bekko snapshot into a RecalldEmbed pack.")
    parser.add_argument("--variant", choices=sorted(VARIANT_SPECS), required=True)
    parser.add_argument("--source", type=Path, required=True, help="Local snapshot directory with model.safetensors + tokenizer.json")
    parser.add_argument("--out", type=Path, required=True, help="Output pack directory")
    parser.add_argument("--generation", type=str, default=None, help="Explicit pack generation string")
    args = parser.parse_args()

    spec = VARIANT_SPECS[args.variant]
    generation = args.generation or spec["default_generation"]
    tokenizer_path = args.source / "tokenizer.json"
    safetensors_path = args.source / "model.safetensors"
    if not tokenizer_path.is_file() or not safetensors_path.is_file():
        raise SystemExit(f"Missing tokenizer.json or model.safetensors in {args.source}")

    args.out.mkdir(parents=True, exist_ok=True)
    bpe_out = args.out / "bekko.bpe"
    weights_out = args.out / spec["weights_filename"]

    bpe_bytes, bpe_sha = compile_bpe(tokenizer_path, bpe_out)
    weights_bytes, weights_sha = compile_weights(safetensors_path, args.variant, weights_out)

    license_src = args.source / "LICENSE"
    if license_src.is_file():
        shutil.copy2(license_src, args.out / "LICENSE")

    manifest = {
        "schemaVersion": 1,
        "generation": generation,
        "variant": args.variant,
        "dimension": 384,
        "weightsFilename": spec["weights_filename"],
        "weightsBytes": weights_bytes,
        "weightsSHA256": weights_sha,
        "bpeFilename": "bekko.bpe",
        "bpeBytes": bpe_bytes,
        "bpeSHA256": bpe_sha,
    }
    manifest_out = args.out / "manifest.json"
    manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
    manifest_out.write_bytes(manifest_bytes)
    manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()

    print(
        json.dumps(
            {
                "variant": args.variant,
                "generation": generation,
                "out": str(args.out),
                "manifestSHA256": manifest_sha,
                "bpeBytes": bpe_bytes,
                "bpeSHA256": bpe_sha,
                "weightsBytes": weights_bytes,
                "weightsSHA256": weights_sha,
            },
            indent=2,
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
