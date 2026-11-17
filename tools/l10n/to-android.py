#!/usr/bin/env python3
"""The Android app's own strings in every language, from the same tables as
iOS (docs/android/testing-and-validation.md §10).

`android/app/src/main/res/values/strings.xml` is the source, and
`android/platform/…/values/strings.xml` for what the platform module says
itself (its notifications): British English, under names the Kotlin code uses. Each string is looked up by its English in
`tools/l10n/[0-9][0-9]-*.json`, the tables the iOS catalogues are filled from
(their keys are iOS's English, with `%@` and `%lld`), and then in
`android-only.json` beside them, for what iOS never says. What is found is
written to `values-<language>/strings.xml`; nothing there is edited by hand.

    to-android.py            write every language; exit 1 if anything is missing
    to-android.py --missing  only list what has no translation yet

Specifiers are always numbered on the way out (`%1$s`, `%2$d`): a plural form
that drops its number must still number what it keeps, or the arguments
misbind (the Arabic crash on iOS, state-of-the-app §3.68).
"""
import glob
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
# Each module with words of its own; each gets its own translations.
MODULES = [os.path.join(ROOT, f"android/{module}/src/main/res") for module in ("app", "platform")]

# The tables' locale → Android's resource qualifier.
LOCALES = {
    "en-US": "en-rUS", "de": "de", "es": "es", "fr": "fr", "it": "it",
    "nl": "nl", "pt-BR": "pt-rBR", "tr": "tr", "ar": "ar",
}
# Every CLDR plural category each language uses, which Android asks for.
PLURAL_FORMS = {
    "en-US": ["one", "other"], "de": ["one", "other"], "es": ["one", "many", "other"],
    "fr": ["one", "many", "other"], "it": ["one", "many", "other"], "nl": ["one", "other"],
    "pt-BR": ["one", "many", "other"], "tr": ["one", "other"],
    "ar": ["zero", "one", "two", "few", "many", "other"],
}


def load_tables():
    merged = {}
    for path in sorted(glob.glob(os.path.join(HERE, "[0-9][0-9]-*.json"))) + [os.path.join(HERE, "android-only.json")]:
        if not os.path.exists(path):
            continue
        for key, values in json.load(open(path, encoding="utf-8")).items():
            merged.setdefault(normalise(key), {}).update(values)
    return merged


def normalise(text):
    """Apostrophes and quotes as one shape, so a curly one matches a straight one."""
    return text.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"')


ANDROID_SPEC = re.compile(r"%(?:(\d+)\$)?([sd])")


def ios_key(android):
    """`%1$s` → `%@`, `%2$d` → `%lld`, in order: the form the tables are keyed by."""
    return ANDROID_SPEC.sub(lambda m: "%@" if m.group(2) == "s" else "%lld", android)


IOS_SPEC = re.compile(r"%(?:(\d+)\$)?(@|lld|ld|d)")


def to_android(text, arg_types):
    """A translation in iOS's form to Android's, every specifier numbered.

    Unnumbered specifiers take the arguments in order, as on iOS; numbered
    ones keep their number. `arg_types` is the English's specifiers in order,
    so a form that names fewer still numbers right.
    """
    counter = [0]

    def replace(m):
        if m.group(1):
            index = int(m.group(1))
        else:
            counter[0] += 1
            index = counter[0]
        kind = "s" if m.group(2) == "@" else "d"
        return f"%{index}${kind}"

    out = IOS_SPEC.sub(replace, text)
    return escape(out)


NUMBERED = re.compile(r"%(\d+)\$([sd])")


def check_specifiers(where, english, translated, plural_form=None):
    """A translation's specifiers against the English's: the same numbers with
    the same types, or a subset for a plural form that spells its number out
    (Arabic's "one" and "two"). Anything else misbinds an argument, which is
    a crash for `%d` handed a string (state-of-the-app §3.68)."""
    want = set(NUMBERED.findall(to_android(english, None)))
    have = set(NUMBERED.findall(translated))
    if have - want or (plural_form is None and have != want):
        problems.append(f"{where}: {sorted(have)} where the English has {sorted(want)}")


problems = []


def escape(text):
    text = text.replace("\\", "\\\\").replace("'", "\\'").replace('"', '\\"').replace("\n", "\\n")
    text = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    if text.startswith("@") or text.startswith("?"):
        text = "\\" + text
    return text


def unescape(text):
    if text is None:
        return ""
    return text.replace("\\'", "'").replace('\\"', '"').replace("\\n", "\n").replace("\\@", "@").replace("\\?", "?")


def read_source(source):
    tree = ET.parse(source)
    strings, plurals = [], []
    for node in tree.getroot():
        if node.get("translatable") == "false":
            continue
        if node.tag == "string":
            strings.append((node.get("name"), unescape(node.text)))
        elif node.tag == "plurals":
            items = {item.get("quantity"): unescape(item.text) for item in node}
            plurals.append((node.get("name"), items))
    return strings, plurals


def main(argv):
    only_missing = "--missing" in argv
    tables = load_tables()
    missing = {}
    written = []
    for res in MODULES:
        source = os.path.join(res, "values/strings.xml")
        if os.path.exists(source):
            written.append((res, translate(source, tables, missing)))

    if missing:
        print(f"{len(missing)} string(s) with no translation in some language:")
        for key in sorted(missing):
            print(f"  {key!r}: {', '.join(sorted(missing[key]))}")
    if problems:
        print(f"{len(problems)} translation(s) whose specifiers would misbind:")
        for problem in problems:
            print(f"  {problem}")
        return 1
    if only_missing:
        return 1 if missing else 0

    for res, out in written:
        for locale, qualifier in LOCALES.items():
            directory = os.path.join(res, f"values-{qualifier}")
            os.makedirs(directory, exist_ok=True)
            with open(os.path.join(directory, "strings.xml"), "w", encoding="utf-8") as f:
                f.write('<?xml version="1.0" encoding="utf-8"?>\n')
                f.write("<!-- Generated by tools/l10n/to-android.py from values/strings.xml and the\n")
                f.write("     translation tables. Do not edit: change the English or the tables. -->\n")
                f.write("<resources>\n")
                f.write("\n".join(out[locale]))
                f.write("\n</resources>\n")
        module = os.path.relpath(res, ROOT).split("/")[1]
        print(f"{module}: {len(LOCALES)} languages: " + ", ".join(f"{l} {sum(1 for x in out[l] if x.lstrip().startswith(('<string', '<plurals')))}" for l in LOCALES))
    return 1 if missing else 0


def translate(source, tables, missing):
    """One module's strings in every language, as lines of XML per locale."""
    strings, plurals = read_source(source)
    out = {locale: [] for locale in LOCALES}

    for name, english in strings:
        if "%" not in english and english.strip() in ("QuietCast", ""):
            continue
        key = normalise(ios_key(english))
        found = tables.get(key, {})
        arg_types = [m.group(2) for m in ANDROID_SPEC.finditer(english)]
        for locale in LOCALES:
            value = found.get(locale)
            if value is None and locale == "en-US":
                continue  # American English falls back to the British where they agree
            if value is None:
                missing.setdefault(key, set()).add(locale)
                continue
            if isinstance(value, dict):
                value = value.get("other", "")
            converted = to_android(value, arg_types)
            check_specifiers(f"{name} ({locale})", english, converted)
            out[locale].append(f'    <string name="{name}">{converted}</string>')

    for name, items in plurals:
        english_other = items.get("other", "")
        key = normalise(ios_key(english_other))
        found = tables.get(key, {})
        arg_types = [m.group(2) for m in ANDROID_SPEC.finditer(english_other)]
        for locale in LOCALES:
            value = found.get(locale)
            if value is None and locale == "en-US":
                continue
            if not isinstance(value, dict):
                missing.setdefault(key + "  (plural)", set()).add(locale)
                continue
            forms = PLURAL_FORMS[locale]
            lines = [f'    <plurals name="{name}">']
            for form in forms:
                text = value.get(form, value.get("other"))
                converted = to_android(text, arg_types)
                check_specifiers(f"{name} ({locale}, {form})", english_other, converted, plural_form=form)
                lines.append(f'        <item quantity="{form}">{converted}</item>')
            lines.append("    </plurals>")
            out[locale].extend(lines)

    return out


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
