#!/bin/bash
# Fails if anything personal from this Mac is in the files or the Git history.
#
# The terms are read from the Mac at run time, so this script holds none of them:
# account name, full name, home folder, computer names, email addresses, serial number,
# and the names and IDs of connected audio devices. Extra terms, one per line, can go in
# .privacy-terms, which Git ignores.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2

work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT
terms="$work/terms"

{
    echo "$HOME"
    echo "/Users/$(id -un)"
    id -F 2>/dev/null
    git config --global user.name
    git config --global user.email
    git config user.email
    scutil --get ComputerName 2>/dev/null
    scutil --get LocalHostName 2>/dev/null
    ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -nE 's/.*"(IOPlatformSerialNumber|IOPlatformUUID)" = "(.*)"/\2/p'
    # Device names that hold a person's name, such as "Sam's iPhone Microphone".
    system_profiler SPAudioDataType 2>/dev/null | sed -nE 's/^ {8}(.*):$/\1/p' | grep -E "['’]s "
    [ -f .privacy-terms ] && cat .privacy-terms
} | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | awk 'length($0) >= 4' | sort -u > "$terms"

if [ ! -s "$terms" ]; then
    echo "privacy-check: could not read any terms to look for" >&2
    exit 2
fi

failed=0
report() { echo "privacy-check: $1" >&2; failed=1; }

# Files that are tracked or about to be, by name and by content.
git ls-files -co --exclude-standard > "$work/files"
grep -niFf "$terms" "$work/files" && report "personal term in a file name"
while IFS= read -r file; do
    [ -f "$file" ] || continue
    grep -aniHFf "$terms" -- "$file" && report "personal term in $file"
    grep -anHE '/Users/[A-Za-z0-9._-]+|/private/tmp/|/var/folders/' -- "$file" \
        | grep -v '^scripts/privacy-check.sh:' && report "local path in $file"
    grep -anHE 'gh[pousr]_[A-Za-z0-9]{20,}|github_pat_|BEGIN [A-Z ]*PRIVATE KEY|AKIA[0-9A-Z]{16}' -- "$file" \
        | grep -v '^scripts/privacy-check.sh:' && report "secret in $file"
    # An image can hold the color profile of the display it was made on, with its name and
    # sometimes its serial number. The profile is compressed, so a text search misses it.
    case "$file" in
        *.png|*.jpg|*.jpeg|*.heic|*.tiff)
            profile=$(sips -g profile "./$file" | sed -nE 's/^ *profile: //p')
            # No answer counts as a failure too.
            case "$profile" in
                "<nil>"|"sRGB IEC61966-2.1") ;;
                *) report "color profile of a display in $file" ;;
            esac ;;
    esac
done < "$work/files"

# Every version of every file, and every commit message.
if git rev-parse -q --verify HEAD >/dev/null; then
    git log --all -p --format='%B' > "$work/history"
    grep -aniFf "$terms" "$work/history" && report "personal term in the Git history"
    grep -anE '^\+.*/Users/[A-Za-z0-9._-]+' "$work/history" \
        | grep -v -F "'/Users/[A-Za-z0-9._-]+" | grep -v -F 'echo "/Users/$(id -un)"' \
        && report "local path in the Git history"

    # Authors: a neutral name, and only GitHub's private address.
    full_name=$(id -F 2>/dev/null)
    git log --all --format='%an%n%cn' | sort -u | grep -iF -- "${full_name:-$(id -un)}" && report "real name on a commit"
    git log --all --format='%ae%n%ce' | sort -u | grep -v '@users\.noreply\.github\.com$' && report "real email address on a commit"
fi

if [ "$failed" -ne 0 ]; then
    echo "privacy-check: FAILED" >&2
    exit 1
fi
echo "privacy-check: passed ($(wc -l < "$terms" | tr -d ' ') terms, $(wc -l < "$work/files" | tr -d ' ') files)"
