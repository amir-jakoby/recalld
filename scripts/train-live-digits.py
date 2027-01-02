#!/usr/bin/env python3
"""Reproduce the optional live digit model on an Apple Silicon Mac.

Only generated words and system fonts enter the training set. All intermediates
stay in a temporary directory. The destination must be a new file. See
docs/PERFORMANCE.md for the reference environment and verification command.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import string
import subprocess
import tempfile

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optimizers
import numpy as np

# Keep these evaluation stems out of the randomly generated training set.
HELD_OUT = """עד עוד מי אם גם פה לך לי אל כך כל בו אז שם
את מתי כמה ימים יפה אולי חבל מסך דרך תיק היום תור קובץ פתוח
סגור מפגש רישום עבודה לקוח מסמך מועד תיאום תכנון ניהול חברים לצפות הקלטה לשמור
סדר מטרות דיון מסירה טיפול מוצר בדיקות עדכונים חיפוש תיקון מערכת דוח דואר שיחה
תחנה שעות כפול משימה תשלום חשבון שירות חלון עברית הזמנה מסלול הגדרה ארכיון פיתוח
רשימה קהילה תיקייה כניסה תקלה פעולה הצעה הסבר מזכרת קבוצה""".split()
FONTS = (
    "ArialHebrew ArialHebrew-Bold Menlo-Regular Menlo-Bold HelveticaNeue HelveticaNeue-Bold "
    "TimesNewRomanPSMT Verdana CourierNewPSMT LucidaGrande AvenirNext-Regular NewPeninimMT "
    "Raanana ArialMT Tahoma-Bold"
).split()
SIZES = (11, 12, 14, 15, 16, 18, 20, 22, 24, 26, 28, 32, 36, 42)
ALPHABET = "_0123456789" + "".join(map(chr, range(0x5D0, 0x5EB))) + "~ "


def examples():
    rng = random.Random(128)
    used = set(HELD_OUT)
    alphabet = "אבגדהוזחטיכלמנסעפצקרשת"

    def sample(chars, lo, hi):
        return "".join(rng.choices(chars, k=rng.randint(lo, hi)))

    for i in range(24000):
        stem = sample(alphabet, 2, 7)
        if rng.random() < 0.17:
            stem = stem[:-1] + rng.choice("ךםןףץ")
        while stem in used:
            stem = sample(alphabet, 3, 7)
        used.add(stem)
        digits = sample(string.digits, 1, 5)
        if i % 13 == 0:
            digits = digits[0] * rng.randint(2, 4)
        latin = sample(string.ascii_letters, 2, 6)
        mark = rng.choice("-:.,%/₪+ @_()'")
        # Half attached numbers, half visually similar controls. Generate every
        # alternative even when unused to preserve the random sequence.
        controls = [
            stem,
            digits + stem,
            stem + "-" + digits,
            stem + mark + digits,
            stem + digits + mark,
            latin + digits,
            stem + latin,
            stem + sample("וילןסךםז", 1, 3),
        ]
        kind = i % 16
        word = stem + digits if kind < 8 else controls[kind - 8]
        bg, fg = rng.choice(
            [(1, 0.05), (0.07, 0.95), (0.1, 0.8), (0.95, 0.18), (0.36, 0.95), (0.92, 0.39)]
        )
        size = rng.choice(SIZES)
        yield dict(
            word=word,
            font=rng.choice(FONTS),
            size=size,
            phase=rng.choice([0, 0.25, 0.5, 0.75]),
            bg=bg,
            fg=fg,
            margin=rng.randint(1, max(3, int(size / 4))),
        )


def grid(a, h, w):

    # Half-pixel bilinear, repeat at outer edges.
    def weights(n, m):
        u = ((np.arange(m) + 0.5) * n / m - 0.5).clip(0, n - 1)
        i = u.astype("i")
        f = (u - i).astype("f")
        return i, np.minimum(i + 1, n - 1), f

    i, j, f = weights(a.shape[1], w)
    tmp = a[:, i] + (a[:, j] - a[:, i]) * f
    i, j, f = weights(a.shape[0], h)
    return tmp[i] + (tmp[j] - tmp[i]) * f[:, None]


def components(image, word, boxes):
    # Training images have a margin with a uniform background. The live
    # detector can clip a margin, so inference estimates polarity globally.
    corners = image[[0, 0, -1, -1], [0, -1, 0, -1]]
    bg = (sum(map(int, corners)) + 2) // 4
    ink = np.abs(image.astype("i2") - bg)
    span = int(ink.max())
    if span < 32:
        return
    rows = np.nonzero(ink * 2 >= span)[0]
    top, bottom = rows.min(), rows.max() + 1
    height = bottom - top
    normalized = ink.astype("f") / span
    runs = np.where(np.diff(np.r_[0, normalized.max(0) >= 0.54, 0]))[0].reshape(-1, 2)
    for left, right in runs:
        pixels = normalized[:, left:right]
        active = np.flatnonzero(pixels.max(1) >= 0.54)
        start, end = active[0], active[-1] + 1
        block = grid(pixels[start:end], 12, 8)
        geometry = [
            (end - start) / height,
            (right - left) / height,
            (bottom - end) / height,
            (start - top) / height,
        ]
        # Core Text advances are in 1/64 pixels. Allow an eighth of a pixel
        # on either side of the center. Mark ambiguous runs as other.
        matches = [i for x, y, i in boxes if (left - 0.125) * 128 <= x + y <= (right + 0.125) * 128]
        label = ALPHABET.find(word[matches[0]]) if len(matches) == 1 else -1
        yield np.r_[block.reshape(-1), np.array(geometry, "f")], label if 0 < label < 38 else 38


def dataset(folder):
    samples = list(examples())
    (folder / "train.json").write_text(json.dumps(samples, ensure_ascii=False))
    renderer = Path(__file__).resolve().with_name("render-live-digits.swift")
    subprocess.run(["xcrun", "swiftc", "-O", renderer, "-o", folder / "render"], cwd=folder, check=True)
    subprocess.run(
        [folder / "render"], cwd=folder, check=True, env=dict(os.environ, RECALLD_HOME=str(folder))
    )
    meta = json.loads((folder / "train.labels").read_text())
    data = np.fromfile(folder / "train.bin", "u1")
    inputs, labels = [], []
    for sample, box in zip(samples, meta, strict=True):
        w, h, start = box["width"], box["height"], box["offset"]
        image = data[start : start + w * h].reshape(h, w)
        for x, y in components(image, sample["word"], box["glyphs"]):
            inputs.append(x)
            labels.append(y)
    print(f"{len(samples)} words, {len(labels)} training runs", flush=True)
    return mx.array(np.stack(inputs)), mx.array(np.array(labels, "i"))


class Glyph(nn.Module):
    def __init__(self):
        super().__init__()
        self.hidden = nn.Linear(100, 64)
        self.output = nn.Linear(64, 40)

    def __call__(self, features):
        return self.output(nn.relu(self.hidden(features)))


def loss(model, inputs, labels):
    return nn.losses.cross_entropy(model(inputs), labels, reduction="mean")


def train(inputs, labels):
    mx.random.seed(23)
    rng = np.random.default_rng(23)
    model = Glyph()
    optimizer = optimizers.AdamW(learning_rate=0.005, weight_decay=0.01)
    differentiate = nn.value_and_grad(model, loss)
    for epoch in range(32):
        if epoch in (20, 28):
            optimizer.learning_rate *= 0.25
        order = rng.permutation(len(inputs))
        for i in range(0, len(inputs), 1536):
            batch = mx.array(order[i : i + 1536].astype("i"))
            cost, gradients = differentiate(model, inputs[batch], labels[batch])
            optimizer.update(model, gradients)
            mx.eval(model.parameters(), optimizer.state, cost)
    weights = np.concatenate(
        [
            np.array(value).ravel()
            for layer in (model.hidden, model.output)
            for value in (layer.weight.T, layer.bias)
        ]
    ).astype("<f2")
    if len(weights) != 9064 or not np.isfinite(weights).all():
        raise ValueError("Invalid weights")
    return weights.tobytes()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose an unused output path")
    with tempfile.TemporaryDirectory(prefix="recalld-digits-") as folder:
        weights = train(*dataset(Path(folder)))
    with args.output.open("xb") as f:
        f.write(weights)
    print(hashlib.sha256(weights).hexdigest())


if __name__ == "__main__":
    main()
