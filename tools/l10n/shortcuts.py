#!/usr/bin/env python3
"""Writes the Siri phrase catalogue, `QuietCast/AppShortcuts.xcstrings`.

A phrase is not a `Text`. The compiler's string extractor never sees an
`AppShortcutPhrase`, so `xcstringstool sync` has nothing to sync from and
`apply.py` has nowhere to put a translation: the phrases live in a table of
their own, `AppShortcuts`, that only the Xcode IDE fills in. Without it the
build trains Siri on the English phrase in every language, which
`Metadata.appintents/root.ssu.yaml` in the built app shows plainly: under
`locale: de` it listed "Play ${applicationName}". A German listener had to
speak English to their phone, or more likely never found out it could be
spoken to at all.

So this is the phrase table's `apply.py`: the catalogue is generated from
`siri-phrases.json`, and refuses to be if the phrases in that file are not the
ones `QuietCastShortcuts.swift` declares.

One entry per shortcut, keyed by its first English phrase. A language may
offer more phrases than English does, or fewer.

    tools/l10n/shortcuts.py            # write the catalogue
    tools/l10n/shortcuts.py --check    # change nothing; fail if it would differ
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
PHRASES = pathlib.Path(__file__).resolve().parent / "siri-phrases.json"
SOURCE = ROOT / "QuietCast" / "AppIntents" / "QuietCastShortcuts.swift"
CATALOG = ROOT / "QuietCast" / "AppShortcuts.xcstrings"
REQUIRED = {"ar", "de", "es", "fr", "it", "nl", "pt-BR", "tr"}
PLACEHOLDER = re.compile(r"\$\{\w+\}")


def declared():
    """Each shortcut's phrases as the Swift source declares them, as keys.

    `\\(.applicationName)` is `${applicationName}` in the table and
    `\\(\\.$item)` is `${item}`.
    """
    shortcuts = []
    for block in re.findall(r"phrases:\s*\[(.*?)\]", SOURCE.read_text(), re.S):
        phrases = []
        for literal in re.findall(r'"((?:[^"\\]|\\.)*)"', block):
            literal = literal.replace(r"\(.applicationName)", "${applicationName}")
            literal = re.sub(r"\\\(\\\.\$(\w+)\)", r"${\1}", literal)
            phrases.append(literal)
        shortcuts.append(phrases)
    return shortcuts


def problems(table):
    found = []
    source = {phrases[0]: phrases for phrases in declared()}
    for key in sorted(set(source) - set(table)):
        found.append(f"{key!r} is declared in QuietCastShortcuts.swift and has no entry")
    for key in sorted(set(table) - set(source)):
        found.append(f"{key!r} has an entry and is not the first phrase of any shortcut")

    for key, languages in table.items():
        wanted = sorted(PLACEHOLDER.findall(key))
        if key in source and languages.get("en") != source[key]:
            found.append(f"{key!r}: the English phrases are not the ones the source declares")
        for missing in sorted(REQUIRED - set(languages)):
            found.append(f"{key!r}: no phrases for {missing}")
        for language, phrases in languages.items():
            if not phrases:
                found.append(f"{key!r} [{language}]: no phrases")
            for phrase in phrases:
                # A phrase without the app's name is refused by the build, and
                # one that loses `${item}` asks Siri to play nothing.
                if sorted(PLACEHOLDER.findall(phrase)) != wanted:
                    found.append(
                        f"{key!r} [{language}] {phrase!r}: placeholders "
                        f"{PLACEHOLDER.findall(phrase)}, wanted {wanted}"
                    )
            if len(set(phrases)) != len(phrases):
                found.append(f"{key!r} [{language}]: the same phrase twice")
    return found


def main():
    table = json.loads(PHRASES.read_text())
    found = problems(table)
    if found:
        print(f"{len(found)} problem(s) with the Siri phrases:\n")
        print("\n".join(found))
        return 1

    strings = {}
    for key, languages in table.items():
        strings[key] = {
            "extractionState": "manual",
            "localizations": {
                language: {"stringSet": {"state": "translated", "values": phrases}}
                for language, phrases in sorted(languages.items())
            },
        }
    catalog = {"sourceLanguage": "en", "strings": strings, "version": "1.0"}
    text = json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    count = sum(len(p) for languages in table.values() for p in languages.values())

    if "--check" in sys.argv[1:]:
        if not CATALOG.exists() or CATALOG.read_text() != text:
            print("AppShortcuts.xcstrings is not what siri-phrases.json says: run tools/l10n/shortcuts.py")
            return 1
        print(f"{count} Siri phrases for {len(table)} shortcuts, as the source declares them")
        return 0

    CATALOG.write_text(text)
    print(f"{count} Siri phrases written for {len(table)} shortcuts")
    return 0


if __name__ == "__main__":
    sys.exit(main())
