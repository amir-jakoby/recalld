#!/usr/bin/env python3
"""Reproduce the live digit model on an Apple Silicon Mac.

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
    "TimesNewRomanPSMT Verdana CourierNewPSMT LucidaGrande AvenirNext-Regular NewPeninimMT Monaco ArialHebrew-Light "
    "Raanana ArialMT Tahoma-Bold"
).split()
# Include slanted and serif digits, plus the letters that look like them.
ADDITIONAL = (
    "Arial-ItalicMT Arial-BoldMT HelveticaNeue-Italic Menlo-Italic Tahoma "
    "CourierNewPS-BoldMT TimesNewRomanPS-ItalicMT Baskerville-Bold Verdana-Italic "
    "Georgia-Italic HelveticaNeue-Light AvenirNext-Medium"
).split()
SIZES = (11, 12, 14, 15, 16, 18, 20, 22, 24, 26, 28, 32, 36, 42)
ALPHABET = "_0123456789" + "".join(map(chr, range(0x5D0, 0x5EB))) + "~ "


def examples():
    rng = random.Random(128)
    used = set(HELD_OUT)
    alphabet = "אבגדהוזחטיכלמנסעפצקרשת"

    def sample(chars, lo, hi):
        return "".join(rng.choices(chars, k=rng.randint(lo, hi)))

    # Include printable ASCII letters, punctuation and Latin-1 symbols.
    marks = string.ascii_letters + string.punctuation + "".join(map(chr, range(0xA1, 0x100))) + "׳״•₪€–—…"
    for i in range(192000):
        stem = sample(alphabet, 2, 7)
        if rng.random() < 0.17:
            stem = stem[:-1] + rng.choice("ךםןףץ")
        while stem in used:
            stem = sample(alphabet, 3, 7)
        used.add(stem)
        digits = sample(string.digits, 1, 5)
        if i % 13 == 0:
            digits = digits[0] * rng.randint(2, 4)
        regular = i < 144000
        font = rng.choice(FONTS + ["system"] if regular else ADDITIONAL)
        kind = i % 16
        if kind < 7:
            word = stem + digits
        elif kind == 7:
            word = rng.choice([stem, digits + stem, sample(string.ascii_letters, 2, 6) + digits])
        else:
            # Letters, punctuation and UI affordances that resemble a digit.
            # Randomize both adjacency and order to avoid position shortcuts.
            if kind < 12:
                mark = rng.choice(marks)
            else:
                mark = rng.choice("OolIiBSZg?,;./:!|+-וילןסךםז")
                if regular and rng.random() < 0.4:
                    font = rng.choice(["Menlo-Regular", "Menlo-Bold", "Monaco"])
            word = stem + rng.choice(
                [mark, mark, mark + digits[:1], digits[-1:] + mark, digits[:1] + mark + digits[-1:]]
            )
        bg, fg = rng.choice(
            [(1, 0.05), (0.07, 0.95), (0.1, 0.8), (0.95, 0.18), (0.36, 0.95), (0.92, 0.39)]
        )
        scale = rng.choice((1, 1, 1, 0.75, 0.6, 0.4, 0.3))
        size = rng.choice(SIZES) if scale == 1 else rng.randrange(20, 61)
        yield dict(
            word=word,
            font=font,
            size=size,
            phase=rng.choice([0, 0.25, 0.5, 0.75]),
            bg=bg,
            fg=fg,
            margin=rng.randint(2, max(4, int(size / 4))),
            scale=scale,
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
    # Match the integer center distances in LiveDigitReader.appendFeatures.
    centers = runs.sum(axis=1)
    advances = np.diff(centers)
    low = advances.min() if len(advances) else 0
    high = advances.max() if len(advances) else 0
    for index, (left, right) in enumerate(runs):
        pixels = normalized[:, left:right]
        active = np.flatnonzero(pixels.max(1) >= 0.54)
        start, end = active[0], active[-1] + 1
        block = grid(pixels[start:end], 12, 8)
        geometry = [
            (end - start) / height,
            (right - left) / height,
            (bottom - end) / height,
            (start - top) / height,
            low / (2 * height),
            high / (2 * height),
            advances[index - 1] / (2 * height) if index else 0,
            advances[index] / (2 * height) if index < len(advances) else 0,
        ]
        # Core Text advances are in 1/64 pixels. Allow an eighth of a pixel
        # on either side of the center. Mark ambiguous runs as other.
        matches = [i for x, y, i in boxes if (left - 0.125) * 128 <= x + y <= (right + 0.125) * 128]
        key = word[matches[0]] if len(matches) == 1 else ""
        label = ALPHABET.find(key) if key else -1
        # Give the most common lookalikes their own rejection classes.
        if key in ("O", "o"):
            label = 39
        elif key in ("?", "!"):
            label = 0
        elif not 1 <= label <= 37:
            label = 38
        yield np.r_[block.reshape(-1), np.array(geometry, "f") * 4], label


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
    inputs = np.stack(inputs)
    labels = np.array(labels, "i")
    rng = np.random.default_rng(197)
    # A trailing caret next to a Hebrew stem resembles the leftmost 1
    # (class 2, no preceding advance). Placing bars inside the stem would
    # train the reader to reject narrow letters such as vav.
    left = np.flatnonzero((labels == 2) & (inputs[:, 102] == 0))
    bars = inputs[rng.choice(left, size=4096)].copy()
    bars[:, :96] = rng.uniform(0.55, 1, (len(bars), 1))
    bars[:, 97] = rng.uniform(0.15, 2.6, len(bars))
    inputs = np.vstack((inputs, bars))
    labels = np.concatenate((labels, np.full(len(bars), 38, "i")))
    return mx.array(inputs), mx.array(labels)


class Glyph(nn.Module):
    def __init__(self):
        super().__init__()
        self.hidden = nn.Linear(104, 128)
        self.output = nn.Linear(128, 40)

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
    for epoch in range(72):
        if epoch in (46, 62):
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
    if len(weights) != 18600 or not np.isfinite(weights).all():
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
