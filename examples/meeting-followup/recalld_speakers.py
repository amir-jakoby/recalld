"""Local speaker review for the optional recap adapter. No model, network or archive access."""

from __future__ import annotations

import collections
import datetime as dt
import difflib
import re
import unicodedata

NUMBERED = re.compile(r"Speaker ([1-9][0-9]{0,3})")
GENERIC = set(
    "me myself you host system speaker participant guest user unknown meeting conference "
    "room recording bot recorder transcript assistant notetaker zoom everyone channel here "
    "אני אורח משתמש חדר דובר משתתף הקלטה".split()
)
RECORDERS = ("fireflies", "notetaker", "otterai", "readassistant", "fathomnotetaker", "meetingnotes")


def display_name(value):
    """Only accept plain multi-part names. No markup, controls, URLs, numbers or directions."""
    if not isinstance(value, str) or not 3 <= len(value) <= 80:
        return None
    name = unicodedata.normalize("NFC", value)
    if any(not (c.isalpha() or c in " '-’׳" or unicodedata.category(c) == "Mn") for c in name):
        return None
    parts = name.split()
    if not 2 <= len(parts) <= 5 or any(not p[0].isalpha() for p in parts):
        return None
    name = " ".join(parts)
    words = re.findall(r"[^\W\d_]+", name.casefold())
    if GENERIC.intersection(words) or any(bot in "".join(words) for bot in RECORDERS):
        return None
    return name


def roster(people):
    names = {}
    duplicate = set()
    if not isinstance(people, list):
        return names
    for p in people:
        if not isinstance(p, dict) or p.get("in_call") is not True:
            continue
        name = display_name(p.get("name"))
        if name:
            key = name.casefold()
            if key in names:
                duplicate.add(key)
            names[key] = name
    return {k: v for k, v in names.items() if k not in duplicate}


def _millis(iso):
    when = dt.datetime.fromisoformat(iso.replace("Z", "+00:00"))
    if when.tzinfo is None:
        raise ValueError("Unscoped time")
    return round(when.timestamp() * 1000)


def _echoes(rows):
    """Ignore near-identical microphone/system overlaps for attribution only."""
    recent = collections.deque()
    echoes = set()
    for row in sorted(rows, key=lambda r: r["offset_ms"]):
        at = row["offset_ms"]
        while recent and at - recent[0][0] > 6500:
            recent.popleft()
        words = re.findall(r"\w+", (row.get("text") or "").casefold())[:120]
        if len(words) < 4:
            continue
        for _, other, tokens in recent:
            if row.get("channel") == other.get("channel"):
                continue
            similarity = difflib.SequenceMatcher(None, words, tokens, autojunk=False)
            if similarity.quick_ratio() >= 0.8 and similarity.ratio() >= 0.8:
                echoes.update((row["chunk_id"], other["chunk_id"]))
        recent.append((at, row, words))
    return echoes


def _evidence(names, rows, scan):
    """One vote per distinct system turn. A boundary belongs to the later turn."""
    remote, confirmed, labels = [], {}, set()
    hits = collections.defaultdict(lambda: collections.defaultdict(dict))
    echoes = _echoes(rows)
    for row in rows:
        if row.get("channel") != "system":
            continue
        start, end = _millis(row["started_at_iso"]), _millis(row["ended_at_iso"])
        cid, offset = row["chunk_id"], row["offset_ms"]
        if type(cid) is not int or type(offset) is not int or offset < 0 or end <= start:
            raise ValueError("Invalid turn")
        label = row.get("speaker_label") or ""
        numbered = NUMBERED.fullmatch(label)
        usable = end - start >= 1500 and cid not in echoes
        if numbered:
            labels.add(label)
        elif usable and label.casefold() in names:
            confirmed.setdefault(names[label.casefold()], offset)
        remote.append((start, end, cid, label if numbered and usable else None, offset))

    samples = scan.get("items")
    if not isinstance(samples, list) or len(samples) > 48:
        return confirmed, labels, {}, False
    planned, examined = scan.get("frames_planned"), scan.get("frames_examined")
    complete = (
        scan.get("scan_complete") is True
        and type(planned) is int and type(examined) is int
        and 0 < planned == examined <= 48 and len(samples) <= examined
    )
    for item in samples:
        if not isinstance(item, dict) or item.get("source") != "zoom_tile":
            complete = False
            continue
        at, name = item.get("observed_at_ms"), display_name(item.get("name"))
        if type(at) is not int or not name or name.casefold() not in names:
            complete = False
            continue
        matches = [turn for turn in remote if turn[0] <= at < turn[1]]
        if len(matches) != 1:
            continue
        start, _, cid, label, offset = matches[0]
        if label is not None:
            person = names[name.casefold()]
            evidence = hits[label][cid]
            moment = offset + at - start
            evidence[person] = min(moment, evidence.get(person, moment))
    return confirmed, labels, hits, complete


def _time(ms):
    return f"{ms // 60000:02d}:{ms // 1000 % 60:02d}"


def _repeated(times):
    return len(times) >= 2 and max(times) - min(times) >= 5000


def section(people, rows, scan, *, hebrew=False, budget=650):
    """Render independently of extraction. A label describes just one meeting."""
    names = roster(people)
    if not names:
        return ""
    confirmed, labels, hits, complete = _evidence(names, rows, scan)
    lines = []
    for name, when in sorted(confirmed.items(), key=lambda pair: pair[1]):
        lines.append(f"{name} · מופיע בתמליל ב־{_time(when)}" if hebrew else f"{name} · named in transcript at {_time(when)}")

    # No majority rule for mixed labels. Report individual highlights separately.
    # A scan that ran out of time can agree on an early stretch and miss a handoff.
    moments = collections.defaultdict(dict)
    mixed = False
    for label, turns in sorted(hits.items(), key=lambda item: int(item[0].split()[1])):
        seen = {name for turn in turns.values() for name in turn}
        conflict = len(seen) > 1
        mixed |= conflict
        if complete and not conflict and len(seen) == 1:
            person = next(iter(seen))
            times = [turn[person] for turn in turns.values()]
            if _repeated(times):
                at = _time(min(times))
                number = label.split()[1]
                lines.append(
                    f"{person} · כנראה דובר {number} · {len(times)} קטעים ב־Zoom, החל מ־{at}"
                    if hebrew else f"{person} · likely {label} · Zoom matched {len(times)} turns, first at {at}"
                )
                continue
        for cid, turn in turns.items():
            if len(turn) == 1:
                person, at = next(iter(turn.items()))
                moments[person][cid] = at

    for name, observed in sorted(moments.items()):
        times = list(observed.values())
        if not _repeated(times):
            continue
        at = _time(min(times))
        lines.append(
            f"{name} · הודגש ב־Zoom ב־{at} · כדאי לבדוק את הקטע"
            if hebrew else f"{name} · Zoom highlight at {at} · check this turn"
        )
    if not lines and labels:
        people_text = ", ".join(sorted(names.values())[:4])
        lines.append(
            f"נצפו בשיחה · {people_text}. אין זיהוי קולי ודאי."
            if hebrew else f"Seen in the call · {people_text}. Voice labels are unconfirmed."
        )
    if not lines:
        return ""
    warnings = []
    if mixed:
        warnings.append("שמות שונים הודגשו תחת אותו מספר דובר." if hebrew else "Different names appeared under the same label.")
    if hits and not complete:
        warnings.append("הסריקה חלקית. יש לבדוק כל קטע בנפרד." if hebrew else "Incomplete scan. Check individual turns.")
    title = "**דוברים**" if hebrew else "**Speakers**"
    # Never displace actions, truncate a name, or lose the uncertainty warning.
    remaining = budget - len(title) - sum(3 + len(line) for line in warnings)
    visible = []
    for line in lines:
        if len(line) + 3 > remaining:
            break
        visible.append(line)
        remaining -= len(line) + 3
    return title + "".join("\n• " + line for line in visible + warnings) if visible else ""
