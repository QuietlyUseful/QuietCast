#!/usr/bin/env python3
"""Writes translations into a String Catalog.

Xcode populates a `.xcstrings` from the IDE; `xcodebuild` extracts into
`.stringsdata` and stops there. So the pipeline is:

    xcodebuild build …                       # produces .stringsdata
    xcrun xcstringstool sync <catalog> …     # keys, from the source
    tools/l10n/apply.py                      # values, from tools/l10n/*.json

Keys always come from the extractor, never from this script: a translation for
a string no longer in the source is dropped, and a new string arrives with no
translations rather than silently missing from the catalogue.
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
# Both catalogues share one translation pool. A string that appears in each —
# "Downloads", "Shuffle", "Can't reach your server" — must read identically
# wherever it is drawn, and the way to guarantee that is one source for both
# rather than a convention nobody checks.
CATALOGS = [
    ROOT / "QuietCast" / "Localizable.xcstrings",
    ROOT / "QuietCastCore" / "Localizable.xcstrings",
    ROOT / "QuietCastWatch" / "Localizable.xcstrings",
    ROOT / "QuietCastWidgets" / "Localizable.xcstrings",
]
DATA = pathlib.Path(__file__).resolve().parent

# Not language. Format-only keys the extractor cannot tell from prose — a bare
# specifier, a separator, the app's own name. Translating them is at best a
# no-op and at worst a way to lose a format specifier in a language nobody on
# this project reads.
DO_NOT_TRANSLATE = {"", "%@", "%lld", "%llds", "-%@", "%@. %@", "·", "QuietCast", "QuietCast Pro"}


def load_translations():
    merged = {}
    # The numbered files only. `siri-phrases.json` beside them is the phrase
    # table's pool, with lists for values, and belongs to `shortcuts.py`.
    for path in sorted(DATA.glob("[0-9][0-9]-*.json")):
        for key, values in json.loads(path.read_text()).items():
            merged.setdefault(key, {}).update(values)
    return merged


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


# `%%` first, so that a percent sign is consumed whole and never read as the
# start of a specifier.
ARGUMENT = re.compile(r"%%|%(?:(\d+)\$)?(@|lld|ld|d|f|\.\d+f)")


def arguments(text):
    """`(position or None, kind)` for each specifier that takes an argument."""
    return [
        (int(m.group(1)) if m.group(1) else None, m.group(2))
        for m in ARGUMENT.finditer(text)
        if m.group(2)
    ]


def embeddings(kept, source, start=0):
    """Every way `kept` can sit inside `source`, in order, as index lists."""
    if not kept:
        return [[]]
    found = []
    for index in range(start, len(source)):
        if source[index] == kept[0]:
            found += [[index] + rest for rest in embeddings(kept[1:], source, index + 1)]
    return found


def numbered(key, value):
    """Numbers the specifiers a plural form keeps, when it drops one.

    **A form that drops its number takes the next argument's place.** Arabic
    writes "one track" and "two tracks" with no numeral, so those forms of
    `%lld tracks · %@` have no `%lld`. Unnumbered specifiers are handed their
    arguments in order, so that `%@` read the *count* as an object pointer and
    the app died: SIGSEGV for a count of 1 and of 2, measured, on any screen
    that drew such a string. Written as `%2$@` it reads the argument it was
    meant to.

    A form that keeps everything, or was numbered by hand, is left alone.
    One that could be numbered two ways (`%lld of %lld` keeping a single
    `%lld`) is refused, because guessing which is how the wrong number gets
    shown without anything failing.
    """
    source = [kind for _, kind in arguments(key)]
    found = arguments(value)
    kept = [kind for _, kind in found]
    if kept == source or any(position is not None for position, _ in found):
        return value
    ways = embeddings(kept, source)
    if len(ways) != 1:
        raise SystemExit(
            f"{key!r}: the form {value!r} keeps {kept} of {source} and could mean "
            f"{len(ways)} different arguments. Number them by hand (%2$@)."
        )
    positions = iter(ways[0])

    def write(match):
        if not match.group(2):
            return match.group(0)
        return f"%{next(positions) + 1}${match.group(2)}"

    return ARGUMENT.sub(write, value)


def declare_source_language(catalog):
    """Makes sure the bundle will contain an `en.lproj`.

    A catalogue compiles to one `.lproj` per language that has something
    written for it, and the source language has nothing written unless a
    string spells its English out (a plural does). The Watch app's three
    strings do not, so its bundle came out with eight languages and no
    English. A bundle that does not list English cannot be matched to it: a
    listener whose languages are English then French would have been given
    the Watch app in French. Where no string states its English, each one
    states it, which costs three lines and makes the folder exist.
    """
    source = catalog.get("sourceLanguage", "en")
    strings = catalog["strings"]
    translatable = [
        (key, entry) for key, entry in strings.items()
        if entry.get("shouldTranslate") is not False and key
    ]
    if any(source in entry.get("localizations", {}) for _, entry in translatable):
        return
    for key, entry in translatable:
        entry.setdefault("localizations", {})[source] = unit(key)


def prune(strings):
    """Drops what the source no longer says.

    A string the sync could not find is marked stale and left in the
    catalogue, which still compiles it into the app: every language keeps
    carrying a sentence nothing can show. Four had built up that way.

    Only safe because `sync.sh` hands the sync *every* extractor's output,
    the App Intents metadata processor's included. Left out, a string that
    is very much in the source reads as stale, and this would delete it.
    """
    removed = []
    for key in list(strings):
        if strings[key].get("extractionState") == "stale":
            del strings[key]
            removed.append(key)
    return removed


def main():
    translations = load_translations()
    missing, applied, seen, removed = [], 0, set(), []

    for path in CATALOGS:
        catalog = json.loads(path.read_text())
        strings = catalog["strings"]
        removed += prune(strings)
        seen |= set(strings)
        applied += apply_to(strings, translations, missing)
        declare_source_language(catalog)
        path.write_text(
            json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        )

    unused = sorted(set(translations) - seen)
    print(f"{applied} translations written across {len(seen)} keys")
    if removed:
        print(f"\n{len(removed)} string(s) no longer in the source, removed:")
        for key in sorted(removed):
            print(f"  {key!r}")
    if unused:
        print(f"\n{len(unused)} translation(s) for strings no longer in the source:")
        for key in unused:
            print(f"  {key!r}")
    if missing:
        unique = sorted(set(missing))
        print(f"\n{len(unique)} string(s) with no translation yet:")
        for key in unique:
            print(f"  {key!r}")
        return 1
    return 0


def apply_to(strings, translations, missing):
    applied = 0
    for key, entry in strings.items():
        if key in DO_NOT_TRANSLATE:
            entry.pop("localizations", None)
            entry["shouldTranslate"] = False
            continue

        values = translations.get(key)
        if not values:
            missing.append(key)
            continue

        localizations = entry.setdefault("localizations", {})
        for locale, value in values.items():
            if isinstance(value, dict):
                # A plural. `{"one": "…", "other": "…"}` becomes the catalogue's
                # own variation shape, which is what makes iOS pick the right
                # form per language rather than this app guessing.
                localizations[locale] = {
                    "variations": {
                        "plural": {
                            form: unit(numbered(key, text)) for form, text in value.items()
                        }
                    }
                }
            else:
                localizations[locale] = unit(value)
            applied += 1

    return applied


if __name__ == "__main__":
    sys.exit(main())
