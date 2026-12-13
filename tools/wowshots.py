#!/usr/bin/env python3
"""Collect StoryTracker photo-mode shots for the My Azeroth Life album.

Reads StoryTracker's SavedVariables file (StoryTracker.lua, parsed as data,
never executed) and WoW's Screenshots folder. For every log entry with
event == "photo" whose screenshot exists, it COPIES the image to
<out>/<Character name>/<file> and writes <file>.md next to it with the
details the blog's photo gallery reads.

A photo taken with an area selected (photo mode's drag-to-select) carries
a crop box. WoW always saves the full screen, so the copy filed here is
cropped with ImageMagick (`magick`). Without ImageMagick, or if cropping
fails, the full image is copied and the box goes in the sidecar as
`crop: "x, y, w, h"` (fractions of the image, top-left origin).

Idempotent: images already in place are not copied again, and an existing
sidecar is never overwritten (it may have been edited by hand). Nothing in
the game folders is ever changed. Python 3 standard library only.
"""

import argparse
import datetime
import os
import re
import shutil
import subprocess
import sys

WOW = "~/Games/battlenet/drive_c/Program Files (x86)/World of Warcraft/_forever_"
DEFAULT_SAVEDVARS = WOW + "/WTF/Account/980903219#1/SavedVariables/StoryTracker.lua"
DEFAULT_SCREENSHOTS = WOW + "/Screenshots"
DEFAULT_OUT = "~/wowshots"

PHOTO_EVENT = "photo"
# The addon logs a shot just before the screenshot is written, up to 0.1 s
# earlier when it first hides the UI, so the file can carry the next second.
STAMP_SLACK_SECONDS = 2


# ---------------------------------------------------------------------------
# Lua SavedVariables parser (data only: tables, strings, numbers, booleans)
# ---------------------------------------------------------------------------

class LuaParseError(ValueError):
    pass


_TOKEN = re.compile(
    r"""
    (?P<ws>\s+)
  | (?P<longcomment>--\[(?P<lceq>=*)\[.*?\](?P=lceq)\])
  | (?P<comment>--[^\n]*)
  | (?P<longstring>\[(?P<lseq>=*)\[.*?\](?P=lseq)\])
  | (?P<string>"(?:[^"\\\n]|\\.|\\\n)*"|'(?:[^'\\\n]|\\.|\\\n)*')
  | (?P<number>0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)
  | (?P<name>[A-Za-z_][A-Za-z0-9_]*)
  | (?P<op>[{}\[\]=,;\-])
    """,
    re.VERBOSE | re.DOTALL,
)

_ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b",
            "f": "\f", "v": "\v", "\\": "\\", '"': '"', "'": "'", "\n": "\n"}


def _unescape(body):
    out = []
    i = 0
    while i < len(body):
        ch = body[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        i += 1
        if i >= len(body):
            raise LuaParseError("dangling backslash in string")
        esc = body[i]
        if esc.isdigit():
            digits = re.match(r"\d{1,3}", body[i:]).group(0)
            out.append(chr(int(digits)))
            i += len(digits)
        elif esc == "x":
            out.append(chr(int(body[i + 1:i + 3], 16)))
            i += 3
        elif esc in _ESCAPES:
            out.append(_ESCAPES[esc])
            i += 1
        else:
            raise LuaParseError("unknown escape \\" + esc)
    return "".join(out)


def _tokens(text):
    pos = 0
    while pos < len(text):
        m = _TOKEN.match(text, pos)
        if not m:
            raise LuaParseError("unexpected character %r at offset %d" % (text[pos], pos))
        pos = m.end()
        kind = m.lastgroup
        if kind in ("lceq", "lseq"):  # inner groups never end a match
            kind = "longcomment" if m.group("longcomment") else "longstring"
        if kind in ("ws", "comment", "longcomment"):
            continue
        yield kind, m.group(kind), m.start()
    yield "eof", None, pos


class _Parser:
    def __init__(self, text):
        self.tokens = list(_tokens(text))
        self.i = 0

    def peek(self):
        return self.tokens[self.i]

    def take(self, kind=None, value=None):
        tok = self.tokens[self.i]
        if (kind and tok[0] != kind) or (value is not None and tok[1] != value):
            raise LuaParseError("expected %s at offset %d, got %r" % (value or kind, tok[2], tok[1]))
        self.i += 1
        return tok

    def value(self):
        kind, text, offset = self.peek()
        if kind == "op" and text == "{":
            return self.table()
        if kind == "op" and text == "-":
            self.take()
            num = self.value()
            if not isinstance(num, (int, float)) or isinstance(num, bool):
                raise LuaParseError("unary minus on a non-number at offset %d" % offset)
            return -num
        self.take()
        if kind == "string":
            return _bytes_to_text(_unescape(text[1:-1]))
        if kind == "longstring":
            body = text[text.index("[", 1) + 1:text.rindex("]", 0, -1)]
            if body.startswith("\n"):
                body = body[1:]
            return _bytes_to_text(body)
        if kind == "number":
            if text.lower().startswith("0x"):
                return int(text, 16)
            if re.fullmatch(r"\d+", text):
                return int(text)
            return float(text)
        if kind == "name" and text in ("true", "false"):
            return text == "true"
        if kind == "name" and text == "nil":
            return None
        raise LuaParseError("unexpected %r at offset %d" % (text, offset))

    def table(self):
        self.take("op", "{")
        result = {}
        n = 0
        while not (self.peek()[0] == "op" and self.peek()[1] == "}"):
            kind, text, _ = self.peek()
            if kind == "op" and text == "[":
                self.take()
                key = self.value()
                self.take("op", "]")
                self.take("op", "=")
                result[key] = self.value()
            elif kind == "name" and self.tokens[self.i + 1][1] == "=" \
                    and text not in ("true", "false", "nil"):
                self.take()
                self.take("op", "=")
                result[text] = self.value()
            else:
                n += 1
                result[n] = self.value()
            if self.peek()[0] == "op" and self.peek()[1] in (",", ";"):
                self.take()
            elif not (self.peek()[0] == "op" and self.peek()[1] == "}"):
                raise LuaParseError("expected , or } at offset %d" % self.peek()[2])
        self.take("op", "}")
        keys = list(result)
        if keys == list(range(1, len(keys) + 1)):
            return [result[k] for k in keys]
        return result


def _bytes_to_text(s):
    # The file is read as latin-1 (one char per byte); strings are UTF-8.
    return s.encode("latin-1").decode("utf-8", "replace")


def parse_savedvariables(text):
    """Parse `Name = value` assignments; returns {name: value}."""
    parser = _Parser(text)
    result = {}
    while parser.peek()[0] != "eof":
        _, name, _ = parser.take("name")
        parser.take("op", "=")
        result[name] = parser.value()
    return result


def load_savedvariables(path):
    with open(path, "rb") as f:
        return parse_savedvariables(f.read().decode("latin-1"))


# ---------------------------------------------------------------------------
# Sidecars
# ---------------------------------------------------------------------------

_YAML_RESERVED = re.compile(r"^(?:~|null|true|false|yes|no|on|off|y|n|[-+]?[\d.]+(?:e[-+]?\d+)?)$", re.I)


def yaml_quote(value):
    return '"' + str(value).replace("\\", "\\\\").replace('"', '\\"') + '"'


def yaml_value(value):
    """Plain scalar when safe, double-quoted when it could be misread."""
    if value is None or value == "":
        return ""
    text = str(value).replace("\n", " ")
    if (":" in text or "#" in text or '"' in text or "'" in text
            or text != text.strip() or text[0] in "-?[]{},&*!|>%@`"
            or _YAML_RESERVED.match(text)):
        return yaml_quote(text)
    return text


def _coord(value):
    return "%.1f" % float(value)


def entry_date(entry):
    date = entry.get("date")
    if isinstance(date, str) and re.match(r"\d{4}-\d{2}-\d{2}", date):
        return date[:10]
    if isinstance(entry.get("time"), (int, float)):
        return datetime.datetime.fromtimestamp(entry["time"]).strftime("%Y-%m-%d")
    return ""


def character_name(entry):
    name = entry.get("name")
    if not name and entry.get("character"):
        name = str(entry["character"]).split("-")[0]
    return str(name or "Unknown")


def valid_crop(entry):
    """The entry's crop box as (x, y, w, h) fractions, or None."""
    crop = entry.get("crop")
    if not isinstance(crop, dict):
        return None
    try:
        x, y, w, h = (float(crop[k]) for k in ("x", "y", "w", "h"))
    except (KeyError, TypeError, ValueError):
        return None
    if w <= 0 or h <= 0 or not (0 <= x < 1 and 0 <= y < 1):
        return None
    return x, y, min(w, 1 - x), min(h, 1 - y)


def sidecar_text(entry, uncropped=False):
    """`uncropped`: the image has a crop box but was copied full size."""
    name = character_name(entry)
    zone = entry.get("zone") or ""
    subzone = entry.get("subzone") or ""
    place = subzone or zone
    where = "%s, %s" % (subzone, zone) if subzone and zone else place
    level = entry.get("level")
    who = "%s, level %s" % (name, level) if level is not None else name
    x, y = entry.get("x"), entry.get("y")
    coords = "%s, %s" % (_coord(x), _coord(y)) if x is not None and y is not None else ""
    lines = [
        "---",
        "title: " + yaml_value("%s in %s" % (name, place) if place else name),
        "date: " + entry_date(entry),
        "alt: " + yaml_quote("Screenshot of %s, in %s." % (who, where) if where
                             else "Screenshot of %s." % who),
        "zone: " + yaml_value(zone),
        "subzone: " + yaml_value(subzone),
        "coords: " + yaml_quote(coords),
        "target: " + yaml_value(entry.get("target")),
        "game_time: " + yaml_quote(entry.get("gameTime") or ""),
        "hud: " + yaml_value(entry.get("hud")),
        "character: " + yaml_value(entry.get("character")),
    ]
    crop = valid_crop(entry) if uncropped else None
    if crop:
        lines.append("crop: " + yaml_quote(", ".join("%.4f" % v for v in crop)))
    lines.append("---")
    return "\n".join(line.rstrip() for line in lines) + "\n"


# ---------------------------------------------------------------------------
# Collecting
# ---------------------------------------------------------------------------

_FILE = re.compile(r"^WoWScrnShot_(\d{6}_\d{6})\.(\w+)$")


def candidate_files(filename):
    """The logged file name, then the same shot a second or two later."""
    yield filename
    m = _FILE.match(filename)
    if not m:
        return
    try:
        stamp = datetime.datetime.strptime(m.group(1), "%m%d%y_%H%M%S")
    except ValueError:
        return
    for seconds in range(1, STAMP_SLACK_SECONDS + 1):
        later = stamp + datetime.timedelta(seconds=seconds)
        yield "WoWScrnShot_%s.%s" % (later.strftime("%m%d%y_%H%M%S"), m.group(2))


# ---------------------------------------------------------------------------
# Cropping (ImageMagick)
# ---------------------------------------------------------------------------

def find_magick():
    return shutil.which("magick")


def image_size(magick, path):
    result = subprocess.run([magick, "identify", "-format", "%w %h", path + "[0]"],
                            capture_output=True, text=True, check=True)
    width, height = result.stdout.split()
    return int(width), int(height)


def crop_pixels(crop, width, height):
    """Fractions -> (w, h, x, y) pixels, kept inside the image."""
    x, y, w, h = crop
    left = min(int(round(x * width)), width - 1)
    top = min(int(round(y * height)), height - 1)
    return (max(1, min(width - left, int(round(w * width)))),
            max(1, min(height - top, int(round(h * height)))), left, top)


def crop_image(magick, source, dest, crop):
    """Write the cropped image to dest (via a temp file, so a failure never
    leaves a partial image that a later run would take as done)."""
    w, h, x, y = crop_pixels(crop, *image_size(magick, source))
    tmp = os.path.join(os.path.dirname(dest), ".wowshots-tmp-" + os.path.basename(dest))
    try:
        subprocess.run([magick, source, "-crop", "%dx%d+%d+%d" % (w, h, x, y), "+repage",
                        "-quality", "95", tmp], capture_output=True, check=True)
        os.replace(tmp, dest)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)


def safe_folder(name):
    cleaned = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", name).strip(" .")
    return cleaned or "Unknown"


def photo_entries(db):
    log = (db or {}).get("screenshotLog") or []
    if isinstance(log, dict):
        log = [log[k] for k in sorted(log, key=str)]
    return [e for e in log if isinstance(e, dict) and e.get("event") == PHOTO_EVENT]


_FIND = object()


def collect(savedvars, screenshots, out, dry_run=False, log=print, magick=_FIND):
    """Copy new photos and write missing sidecars. Returns a summary dict.
    `magick`: ImageMagick's path, None for no cropping, default: look it up."""
    if magick is _FIND:
        magick = find_magick()
    data = load_savedvariables(savedvars)
    db = data.get("StoryTrackerDB")
    if not isinstance(db, dict):
        raise LuaParseError("no StoryTrackerDB table in " + savedvars)
    entries = photo_entries(db)
    all_log = db.get("screenshotLog") or []
    claimed = {e.get("file") for e in (all_log if isinstance(all_log, list) else [])
               if isinstance(e, dict)}

    summary = {"photos": len(entries), "copied": {}, "sidecars": 0,
               "missing": [], "new_folders": [], "cropped": 0, "uncropped": [],
               "magick": magick}
    for entry in entries:
        logged = entry.get("file")
        if not isinstance(logged, str) or not logged:
            summary["missing"].append("(no file name)")
            continue
        source = None
        for name in candidate_files(os.path.basename(logged)):
            if name != logged and name in claimed:
                continue  # another logged shot owns that file
            path = os.path.join(screenshots, name)
            if os.path.isfile(path):
                source = path
                break
        if not source:
            summary["missing"].append(logged)
            continue

        folder_name = safe_folder(character_name(entry))
        folder = os.path.join(out, folder_name)
        dest = os.path.join(folder, os.path.basename(source))
        sidecar = dest + ".md"
        if not os.path.isdir(folder) and folder_name not in summary["new_folders"]:
            summary["new_folders"].append(folder_name)
        crop = valid_crop(entry)
        shown = os.path.join(folder_name, os.path.basename(dest))
        uncropped = False
        if not os.path.exists(dest):
            summary["copied"][folder_name] = summary["copied"].get(folder_name, 0) + 1
            action = "crop" if crop and magick else "copy"
            log(("would %s " if dry_run else "%s ") % action + shown)
            if not dry_run:
                os.makedirs(folder, exist_ok=True)
                if action == "crop":
                    try:
                        crop_image(magick, source, dest, crop)
                        summary["cropped"] += 1
                    except (OSError, ValueError, subprocess.CalledProcessError) as err:
                        log("  could not crop (%s); copied full size" % err)
                        action = "copy"
                if action == "copy":
                    shutil.copy2(source, dest)
            if crop and action == "copy":
                uncropped = True
                summary["uncropped"].append(shown)
            elif dry_run and action == "crop":
                summary["cropped"] += 1
        elif crop:
            # Filed by an earlier run: cropped unless it is still full size.
            uncropped = not magick
            if magick:
                try:
                    uncropped = image_size(magick, dest) == image_size(magick, source)
                except (OSError, ValueError, subprocess.CalledProcessError):
                    uncropped = False
        if not os.path.exists(sidecar):
            summary["sidecars"] += 1
            if not dry_run:
                os.makedirs(folder, exist_ok=True)
                # "x": never replace a sidecar, even one created meanwhile.
                with open(sidecar, "x", encoding="utf-8", newline="\n") as f:
                    f.write(sidecar_text(entry, uncropped=uncropped))
    return summary


def print_summary(summary, dry_run=False, log=print):
    verb = "would copy" if dry_run else "copied"
    total = sum(summary["copied"].values())
    log("%d photo%s in the log; %s %d new." % (
        summary["photos"], "" if summary["photos"] == 1 else "s", verb, total))
    for folder in sorted(summary["copied"]):
        log("  %s: %d new" % (folder, summary["copied"][folder]))
    if summary["new_folders"]:
        log(("New character folders" + (" (would create)" if dry_run else "") + ": ")
            + ", ".join(summary["new_folders"]))
    if summary["cropped"]:
        log("%s %d to the selected area." % ("Would crop" if dry_run else "Cropped", summary["cropped"]))
    if summary["uncropped"]:
        why = "ImageMagick (magick) not found" if not summary.get("magick") else "cropping failed"
        log("%s: %d with a selected area %s full size, crop box in the sidecar: %s" % (
            why, len(summary["uncropped"]), "would be copied" if dry_run else "copied",
            ", ".join(summary["uncropped"])))
    if summary["sidecars"]:
        log("%s %d sidecar%s." % ("Would write" if dry_run else "Wrote", summary["sidecars"],
                                  "" if summary["sidecars"] == 1 else "s"))
    if summary["missing"]:
        log("Not found in the Screenshots folder (%d): %s" % (
            len(summary["missing"]), ", ".join(summary["missing"])))


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Copy StoryTracker photo-mode shots, with gallery sidecars, into a folder per character.")
    parser.add_argument("--savedvars", default=DEFAULT_SAVEDVARS, help="StoryTracker.lua SavedVariables file")
    parser.add_argument("--screenshots", default=DEFAULT_SCREENSHOTS, help="WoW Screenshots folder")
    parser.add_argument("--out", default=DEFAULT_OUT, help="output folder (default ~/wowshots)")
    parser.add_argument("--dry-run", action="store_true", help="show what would happen; change nothing")
    args = parser.parse_args(argv)

    savedvars = os.path.expanduser(args.savedvars)
    screenshots = os.path.expanduser(args.screenshots)
    out = os.path.expanduser(args.out)
    if not os.path.isfile(savedvars):
        print("wowshots: SavedVariables file not found: " + savedvars, file=sys.stderr)
        return 2
    if not os.path.isdir(screenshots):
        print("wowshots: Screenshots folder not found: " + screenshots, file=sys.stderr)
        return 2
    try:
        summary = collect(savedvars, screenshots, out, dry_run=args.dry_run)
    except LuaParseError as err:
        print("wowshots: could not read %s: %s" % (savedvars, err), file=sys.stderr)
        return 1
    print_summary(summary, dry_run=args.dry_run)
    return 0


if __name__ == "__main__":
    sys.exit(main())
