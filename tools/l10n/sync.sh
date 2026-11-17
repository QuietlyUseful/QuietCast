#!/bin/bash
# Brings both String Catalogs up to date with the source, fills them in, and
# checks the result.
#
#   tools/l10n/sync.sh <derived-data-path>
#
# The derived data must hold a build of the current source. `xcodebuild`
# extracts every localisable string into `.stringsdata` files beside each
# target's object files and stops there: copying them into the catalogue is
# something only the Xcode IDE does by itself. So after adding or rewording
# any string:
#
#   xcodebuild build … -derivedDataPath <dir>   # extracts
#   tools/l10n/sync.sh <dir>                    # keys, values, checks
#   (add what it reports missing to tools/l10n/NN-*.json, and run it again)
#
# A Siri phrase is different: nothing extracts it. Change one in
# QuietCastShortcuts.swift and this refuses until siri-phrases.json agrees.
#
# Exits non-zero while any string lacks a translation or fails verification.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DERIVED="${1:?usage: tools/l10n/sync.sh <derived-data-path>}"
INTERMEDIATES="$DERIVED/Build/Intermediates.noindex"

[[ -d "$INTERMEDIATES" ]] || { echo "no build found in $DERIVED" >&2; exit 2; }

# newest_stringsdata <target>: one `.stringsdata` per source file, the newest.
#
# **Every build variant leaves its own copy**, Debug-iphonesimulator and
# Debug-iphoneos among them, and a variant not built since keeps the strings
# of that day. Syncing all of them kept a sentence alive that the source had
# replaced, because a device build from six days earlier still carried it
# (2026-10-10): nothing is ever marked stale while any old copy names it.
newest_stringsdata() {
  find "$INTERMEDIATES" -path "*/$1.build/Objects-normal/*" -name '*.stringsdata' -print0 \
    | xargs -0 stat -f '%m %N' \
    | awk '{ time = $1; $1 = ""; path = substr($0, 2); n = split(path, parts, "/"); name = parts[n];
             if (!(name in best) || time > when[name]) { best[name] = path; when[name] = time } }
           END { for (name in best) print best[name] }' \
    | sort
}

# sync_catalog <catalogue> <target> <source directory>…
sync_catalog() {
  local catalog="$1" target="$2"
  shift 2
  local sources=("$@")
  local files=() file name dir found

  # **Only the output of files that still exist.** Derived data keeps the
  # `.stringsdata` of a source file deleted since the last clean build, and
  # syncing it would bring that file's strings back from the dead, to be
  # translated and shipped for a screen that no longer exists.
  #
  # One file has no source file of its own and must still be read:
  # `ExtractedAppShortcutsMetadata.stringsdata`, written by the App Intents
  # metadata processor rather than the compiler. It is where a parameter
  # summary (`Summary("Play \(\.$item)")`) is extracted to, and leaving it out
  # marks that string stale exactly as if it had been deleted.
  while IFS= read -r file; do
    name="$(basename "$file" .stringsdata)"
    found=""
    for dir in "${sources[@]}"; do
      [[ -n "$(find "$ROOT/$dir" -name "$name.swift" -print -quit)" ]] && found=1
    done
    if [[ "$name" == "ExtractedAppShortcutsMetadata" || -n "$found" ]]; then
      files+=("$file")
    fi
  done < <(newest_stringsdata "$target")

  if (( ${#files[@]} == 0 )); then
    echo "no .stringsdata for $target in $DERIVED: build first" >&2
    exit 2
  fi

  # **Refuse a build that failed, or is older than the source.** A file that
  # did not compile has no `.stringsdata`, or last time's, and `sync` calls
  # every string it does not see stale, which `apply.py` then deletes: a
  # failed build once took 18,000 lines out of the app's catalogue
  # (2026-10-18), compiling 37 of the app's 67 files. Every source file of
  # the target's own folder must have been extracted. (Not "since it last
  # changed": the build system skips a file whose content has not changed,
  # so a touched file keeps its older extraction, which is still right.)
  local source extracted stale=()
  while IFS= read -r source; do
    name="$(basename "$source" .swift)"
    extracted=""
    for file in "${files[@]}"; do
      [[ "$(basename "$file" .stringsdata)" == "$name" ]] && extracted="$file"
    done
    if [[ -z "$extracted" ]]; then
      stale+=("${source#"$ROOT"/}")
    fi
  done < <(find "$ROOT/${sources[0]}" -name '*.swift')
  if (( ${#stale[@]} > 0 )); then
    echo "refusing: $target has ${#stale[@]} source file(s) never extracted, so its build failed; build it first:" >&2
    printf '  %s\n' "${stale[@]:0:10}" >&2
    exit 2
  fi

  xcrun xcstringstool sync "$catalog" --stringsdata "${files[@]}"
  echo "$target: synced from ${#files[@]} files"
}

sync_catalog "$ROOT/QuietCast/Localizable.xcstrings" QuietCast QuietCast
sync_catalog "$ROOT/QuietCastCore/Localizable.xcstrings" QuietCastCore QuietCastCore
# The Watch app compiles two of Core's files as its own, so its sources are
# in both folders.
sync_catalog "$ROOT/QuietCastWatch/Localizable.xcstrings" QuietCastWatch QuietCastWatch QuietCastCore
# The widgets are a bundle of their own too (1.3), with one of Core's files.
sync_catalog "$ROOT/QuietCastWidgets/Localizable.xcstrings" QuietCastWidgets QuietCastWidgets QuietCastCore

status=0
( cd "$ROOT" && python3 tools/l10n/apply.py ) || status=1
# The Siri phrases, which no extractor reaches: see shortcuts.py.
( cd "$ROOT" && python3 tools/l10n/shortcuts.py ) || status=1
( cd "$ROOT" && python3 tools/l10n/verify.py ) || status=1

# Editing an `.xcstrings` does not reliably rebuild it: the build system has
# been seen to test the previous strings. Touching it does.
touch "$ROOT/QuietCast/Localizable.xcstrings" "$ROOT/QuietCastCore/Localizable.xcstrings" \
  "$ROOT/QuietCastWatch/Localizable.xcstrings" "$ROOT/QuietCastWidgets/Localizable.xcstrings" \
  "$ROOT/QuietCast/AppShortcuts.xcstrings"

exit "$status"
