#!/bin/sh
# Use the same manifest for Xcode and CI. A build from the Xcode GUI has no Node on PATH.
set -eu
# SwiftPM and Xcode both resolve binary targets before any target build phase runs.
if [ "$#" = 1 ] && [ "$1" = --build ]; then
    # CI restored the framework from a cache keyed by its sources, toolchain and this script.
    if [ "${ADBLOCK_RESTORED:-}" = true ] && [ -d .build/AdblockFFI.xcframework ]; then exit 0; fi
    crate=Core/AdblockFFI
    output=.build/AdblockFFI.xcframework
    mkdir -p .build
    work=$(mktemp -d .build/adblock.XXXXXX)
    trap 'rm -rf "$work"' EXIT
    set --
    for target in aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin; do
        cargo build --locked --release --manifest-path "$crate/Cargo.toml" \
            --target-dir .build/adblock --target "$target"
        set -- "$@" -library "$PWD/.build/adblock/$target/release/libadblock_ffi.a" -headers "$PWD/$crate/include"
    done
    xcodebuild -create-xcframework "$@" -output "$work/AdblockFFI.xcframework"
    if ! diff -qr "$work/AdblockFFI.xcframework" "$output" >/dev/null 2>&1; then
        rm -rf "$output"
        mv "$work/AdblockFFI.xcframework" "$output"
    fi
    exit 0
fi

if [ "$#" != 2 ] || { [ "$1" != --check ] && [ "$1" != --copy ]; }; then
    echo "usage: scripts/third-party.sh --build | --copy|--check <Xenon.app>" >&2
    exit 2
fi

manifest() { /usr/bin/plutil -extract "$1" raw scripts/third-party.json; }
missing() {
    echo "error: Missing or outdated $1. Please run pnpm install --frozen-lockfile" >&2
    exit 1
}

# Everything is prepared here first, so a stopped build leaves neither partial files nor scraps. Xcode's script sandbox
# lets the script write to TEMP_DIR, which shares a volume with the app, so moving a finished file replaces it whole.
[ -n "${TEMP_DIR:-}" ] || mkdir -p .build
work=$(mktemp -d "${TEMP_DIR:-.build}/third-party.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Joins the rule files a package's list names into $work/Rules.json. The list decides what ships and in which order:
# when two files define the same rule, the extension's loader keeps the later one. A JSON string never spans lines,
# so the indentation can go.
merged_rules() {
    /usr/bin/plutil -extract references xml1 -o - "$root/$rules" |
        sed -n 's|^.*<string>https://raw.githubusercontent.com/[^/]*/[^/]*/[^/]*/\(.*\)</string>$|\1|p' >"$work/references"
    set --
    while IFS= read -r file; do
        [ -s "$root/$file" ] || missing "$root/$file"
        set -- "$@" "$root/$file"
    done <"$work/references"
    if [ "$#" = 0 ] || [ "$#" != "$(/usr/bin/plutil -extract references raw "$root/$rules")" ]; then
        missing "$root/$rules"
    fi
    LC_ALL=C awk '
        { sub(/^[[:space:]]+/, ""); sub(/\r$/, "") }
        FNR == 1 { printf "%s", (NR == 1 ? "[" : ",") }
        { printf "%s", $0 }
        END { print "]" }
    ' "$@" >"$work/Rules.json"
    /usr/bin/plutil -convert json -o /dev/null "$work/Rules.json" >&2 || {
        echo "error: The rules $root/$rules names do not form valid JSON" >&2
        exit 1
    }
}

# Puts a file prepared in $work into the app, or compares the app's copy with it.
bundle() {
    if [ "$action" = --copy ]; then mv "$work/$1" "$destination/$1"; else cmp "$work/$1" "$destination/$1"; fi
}

action=$1
index=0
while package=$(manifest "packages.$index.package" 2>/dev/null); do
    root=node_modules/$package
    pin=$(/usr/bin/plutil -extract "devDependencies.$package" raw package.json)
    [ -s "$root/package.json" ] || missing "$root"
    case "$pin" in
        github:*) ;; # The frozen lockfile pins the commit and tarball integrity, not an npm version.
        *) [ "$(/usr/bin/plutil -extract version raw "$root/package.json")" = "$pin" ] || missing "$root" ;;
    esac
    destination="$2/$(manifest "packages.$index.destination")"
    if [ "$1" = --copy ]; then mkdir -p "$destination"; fi
    n=0
    count=$(manifest "packages.$index.files")
    while [ "$n" -lt "$count" ]; do
        file=$(manifest "packages.$index.files.$n")
        [ -s "$root/$file" ] || missing "$root/$file"
        if [ "$1" = --copy ]; then
            cp "$root/$file" "$destination/"
        else
            cmp "$root/$file" "$destination/${file##*/}"
        fi
        n=$((n + 1))
    done
    [ "$n" -gt 0 ] || missing "$root files"
    if rules=$(manifest "packages.$index.rules" 2>/dev/null); then
        merged_rules
        bundle Rules.json
    fi
    if bangs=$(manifest "packages.$index.bangs" 2>/dev/null); then
        /usr/bin/osascript -l JavaScript "$(dirname "$0")/third-party-bangs.js" "$root/$bangs" >"$work/Bangs.json" || {
            echo "error: $root/$bangs has no usable bang list" >&2
            exit 1
        }
        bundle Bangs.json
    fi
    index=$((index + 1))
done
[ "$index" -gt 0 ] || missing scripts/third-party.json

# Downloads a list and keeps the copy that `valid` accepts. Development can go on with the last good copy, but a release
# never ships one: nothing says how old it is.
download() {
    valid=$1 name=$2 address=$3 saved=$4
    if curl -q -fsSL --proto '=https' --retry 3 --retry-all-errors --max-time 30 -o "$work/list" "$address" &&
        "$valid" "$work/list"; then
        mv "$work/list" "$saved"
    elif [ "${CONFIGURATION:-}" = Release ]; then
        echo "error: $name has no valid download, and a release cannot use a cached copy" >&2
        exit 1
    elif "$valid" "$saved"; then
        echo "warning: Using cached $name" >&2
    else
        echo "error: $name has no valid download or cached copy" >&2
        exit 1
    fi
}

# The default lists ship offline. Runtime and build read the same catalog.
valid_list() {
    [ -s "$1" ] && LC_ALL=C awk '
        NR == 1 && !/^(!?\[Adblock[^]]*\]|! (Title|Checksum): .+)/ { exit }
        /^[[:space:]]*[^![:space:][]/ { rule = 1; exit }
        END { exit !rule }
    ' "$1"
}

bundle_filters() {
    resources="$2/FilterLists"
    cache=.build/FilterLists
    if [ "$1" = --copy ]; then
        mkdir -p "$cache" "$resources"
        /usr/bin/plutil -extract filters json -o "$resources/catalog.json" scripts/third-party.json
    else
        # Only verification has Node. Once the records match, the loop below checks the packaged defaults.
        node "$(dirname "$0")/check-filter-catalog.mjs" "$resources/catalog.json"
    fi
    count=$(manifest filters)
    index=0
    while [ "$index" -lt "$count" ]; do
        key=filters.$index
        index=$((index + 1))
        [ "$(manifest "$key.defaultOn")" = true ] || continue
        id=$(manifest "$key.id")
        name=$(manifest "$key.name")
        file="$resources/$id.txt"
        if [ "$1" = --copy ]; then
            download valid_list "$name" "$(manifest "$key.address")" "$cache/$id.txt"
            cp "$cache/$id.txt" "$file"
        fi
        valid_list "$file" || { echo "error: Invalid bundled $name" >&2; exit 1; }
    done
}
valid_domain_list() {
    [ -s "$1" ] && LC_ALL=C awk '
        /^[[:space:]]*($|#)/ { next }
        /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$/ { domains++; next }
        /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$/ { next }
        { bad = 1; exit }
        END { exit (bad || domains == 0) }
    ' "$1"
}

bundle_adult_sites() {
    id=$(manifest adultSites.id 2>/dev/null) || return 0
    name=$(manifest adultSites.name)
    address=$(manifest adultSites.address)
    cache=.build/AdultSites
    file="$2/AdultSites.txt"
    if [ "$1" = --copy ]; then
        mkdir -p "$cache"
        download valid_domain_list "$name" "$address" "$cache/$id.txt"
        cp "$cache/$id.txt" "$file"
    fi
    valid_domain_list "$file" || { echo "error: Invalid bundled $name" >&2; exit 1; }
}
bundle_filters "$@"
bundle_adult_sites "$@"
if [ "$1" = --copy ]; then exit 0; fi

cmp LICENSE "$2/LICENSE"
if [ -f XenonApp/Resources/AdultSiteAdditions.txt ]; then
    cmp XenonApp/Resources/AdultSiteAdditions.txt "$2/AdultSiteAdditions.txt"
fi
# Settings reads the list as committed, and every component on it has the licence text it names.
cmp XenonApp/Resources/Acknowledgements.json "$2/Acknowledgements.json"
index=0
while /usr/bin/plutil -extract "$index.id" raw "$2/Acknowledgements.json" >/dev/null 2>&1; do
    if file=$(/usr/bin/plutil -extract "$index.licenseFile" raw "$2/Acknowledgements.json" 2>/dev/null) && [ ! -s "$2/$file" ]; then
        echo "error: $file, a licenseFile in Acknowledgements.json, is not in the app" >&2
        exit 1
    fi
    index=$((index + 1))
done
