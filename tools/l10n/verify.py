#!/usr/bin/env python3
"""Checks a String Catalog for the mistakes that only show up in another language.

A wrong translation is a bad review. A **format specifier bound to the wrong
argument** is a crash, and it is invisible in the language the developer runs
the app in. So this works out which argument every specifier in every
translation reads, and compares that against what the call site passes.

Two ways to get it wrong, both found in this catalogue:

- a translation with a specifier the source has no argument for, which reads
  past the end of the argument list;
- a plural form that *drops* a specifier and leaves the rest unnumbered.
  Arabic writes "one track" with no numeral, so `%lld tracks · %@` became
  "… · %@" for one and for two, and that `%@` then read the count as an object
  pointer: SIGSEGV on any screen that drew it, for exactly those two counts.
  A form that keeps fewer specifiers than its source must number the ones it
  keeps (`%2$@`). `apply.py` does that when it writes; this refuses the rest.

Also flags markdown emphasis lost in translation, since `Text` renders it and a
stray `**` is visible.
"""
import json
import pathlib
import plistlib
import re
import sys

CATALOGS = [
    pathlib.Path("QuietCast/Localizable.xcstrings"),
    pathlib.Path("QuietCastCore/Localizable.xcstrings"),
    pathlib.Path("QuietCastWatch/Localizable.xcstrings"),
    pathlib.Path("QuietCastWidgets/Localizable.xcstrings"),
]
# `%%` first, so that a percent sign is consumed whole and never read as the
# start of a specifier. `%1$lld` and `%lld` are the same argument: the
# extractor writes the positional form into the source-language entry and the
# plain form into the key.
ARGUMENT = re.compile(r"%%|%(?:(\d+)\$)?(@|lld|ld|d|f|\.\d+f)")
PLACEHOLDER = re.compile(r"\$\{\w+\}")
# Forms that may say the number in words, and so leave its specifier out.
MAY_DROP = {"zero", "one", "two"}


def arguments(text):
    """`(position or None, kind)` for each specifier that takes an argument."""
    return [
        (int(m.group(1)) if m.group(1) else None, m.group(2))
        for m in ARGUMENT.finditer(text)
        if m.group(2)
    ]


def binding_problem(key, value, form):
    """Why `value` would read the wrong arguments, or `None`."""
    source = [kind for _, kind in arguments(key)]
    found = arguments(value)
    explicit = [position for position, _ in found if position is not None]

    if explicit and len(explicit) != len(found):
        return "mixes numbered and unnumbered specifiers"
    kept = [kind for _, kind in found]
    if not explicit and len(kept) < len(source) and kept != source[: len(kept)]:
        # The one that crashed.
        return (
            f"keeps {kept} of {source} without numbering them, "
            "so each reads the wrong argument"
        )

    used = set()
    for index, (position, kind) in enumerate(found):
        position = position or index + 1
        if position > len(source):
            return f"reads argument {position}, and only {len(source)} are passed"
        if source[position - 1] != kind:
            return (
                f"reads argument {position} as %{kind}, "
                f"and it is passed as %{source[position - 1]}"
            )
        used.add(position)

    if form not in MAY_DROP and len(used) != len(source):
        return f"uses {len(used)} of the {len(source)} arguments {source}"
    # A stray `%` in a format string is read as the start of a specifier:
    # "100% sicher" is `% s`, and takes an argument nobody passed.
    if source and "%" in ARGUMENT.sub("", value):
        return "has a bare % (write %%)"
    return None


def units(localization):
    if "stringUnit" in localization:
        yield None, localization["stringUnit"]["value"]
    for form, unit in localization.get("variations", {}).get("plural", {}).items():
        yield form, unit["stringUnit"]["value"]


# Every locale the app ships. `en-GB` is deliberately absent: the source
# strings are already British, so it falls back to them and carrying a
# duplicate copy would be one more thing to keep in step.
REQUIRED = {"ar", "de", "es", "fr", "it", "nl", "pt-BR", "tr"}


# The sentences iOS shows when it asks for a permission. They live in
# `Info.plist`, in English, and are translated through a table of their own.
INFO_PLIST = pathlib.Path("QuietCast/Info.plist")
INFO_STRINGS = pathlib.Path("QuietCast/InfoPlist.xcstrings")


def permission_problems():
    """Every `…UsageDescription` in Info.plist, in every language.

    A permission prompt is the one moment the app asks the listener for
    something, and it was the one screen left in English: `Info.plist` holds
    a single sentence and iOS shows it to everybody unless `InfoPlist.strings`
    says otherwise. Nothing fails without it. Adding a second permission
    without translating it fails here.
    """
    if not INFO_PLIST.exists():
        return []
    plist = plistlib.loads(INFO_PLIST.read_bytes())
    wanted = {key: value for key, value in plist.items() if key.endswith("UsageDescription")}
    strings = {}
    if INFO_STRINGS.exists():
        strings = json.loads(INFO_STRINGS.read_text()).get("strings", {})

    found = []
    for key, english in sorted(wanted.items()):
        localizations = strings.get(key, {}).get("localizations", {})
        absent = REQUIRED - set(localizations)
        if absent:
            found.append(f"InfoPlist.xcstrings {key!r}\n    no translation for {', '.join(sorted(absent))}")
        stated = localizations.get("en", {}).get("stringUnit", {}).get("value")
        if stated is not None and stated != english:
            found.append(f"InfoPlist.xcstrings {key!r}\n    the English is not the sentence in Info.plist")
    for key in sorted(set(strings) - set(wanted)):
        if key.endswith("UsageDescription"):
            found.append(f"InfoPlist.xcstrings {key!r}\n    translated, and not in Info.plist")
    return found


def main():
    problems = permission_problems()
    for path in CATALOGS:
        if not path.exists():
            continue
        catalog = json.loads(path.read_text())
        for key, entry in catalog.get("strings", {}).items():
            if entry.get("shouldTranslate") is False:
                continue
            wants_markdown = "**" in key
            # **A string can be partly translated, and that is the failure mode
            # a spot check misses.** One with an `en-US` override but no German
            # looked "translated" to the earlier version of this script and
            # shipped as English on a German phone — found by screenshot, which
            # is not a method that scales to 299 strings times 8 languages.
            have = set(entry.get("localizations", {}))
            absent = REQUIRED - have
            if absent:
                problems.append(
                    f"{path.parent.name} {key!r}\n    no translation for {', '.join(sorted(absent))}"
                )
            for locale, localization in entry.get("localizations", {}).items():
                for form, value in units(localization):
                    where = f"{path.parent.name} [{locale}{'/' + form if form else ''}] {key!r}"
                    # A plural variant may legitimately drop the number: "One
                    # bookmark" reads better than "1 bookmark", and every
                    # language with a `one` category does it. What it may never
                    # do is read an argument that is not there, or leave the
                    # ones it keeps to be handed out in the wrong order.
                    problem = binding_problem(key, value, form)
                    if problem:
                        problems.append(f"{where}\n    {value!r} {problem}")
                    # App Intents placeholders, `${item}`: dropped or renamed in a
                    # translation, Siri reads the phrase with nothing in it.
                    if sorted(PLACEHOLDER.findall(value)) != sorted(PLACEHOLDER.findall(key)):
                        problems.append(f"{where}\n    placeholders {PLACEHOLDER.findall(key)} became {PLACEHOLDER.findall(value)}")
                    if wants_markdown and value.count("**") != key.count("**"):
                        problems.append(f"{where}\n    markdown emphasis is unbalanced")

    if problems:
        print(f"{len(problems)} problem(s):\n")
        print("\n".join(problems))
        return 1
    print("every translation reads the arguments its source passes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
