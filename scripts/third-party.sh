#!/bin/sh
# Use the same manifest for Xcode and CI. A build from the Xcode GUI has no Node on PATH.
set -eu
# SwiftPM and Xcode both resolve binary targets before any target build phase runs.
if [ "$#" = 1 ] && [ "$1" = --build ]; then
    # CI restored the framework from a cache keyed by its sources, toolchain and this script.
    if [ "${ADBLOCK_RESTORED:-}" = true ] && [ -d .build/AdblockFFI.xcframework ]; then exit 0; fi
    crate=Core/AdblockFFI
    framework=AdblockFFI.xcframework
    output=.build/$framework
    mkdir -p .build
    work=$(mktemp -d .build/adblock.XXXXXX)
    targets="aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin"
    cache=
    staging=
    trap 'rm -rf "$work"; if [ -n "$staging" ]; then rm -rf "$staging"; fi' EXIT
    # The checkout path never enters the key. Include uncommitted sources and headers, but not Cargo outputs.
    if [ "${CI:-}" != true ] && [ -n "${HOME:-}" ]; then
        find "$crate" -name target -prune -o -type f -exec shasum -a 256 {} + > "$work/files"
        {
            LC_ALL=C sort "$work/files"
            shasum -a 256 rust-toolchain.toml
            shasum -a 256 < "$0"
            echo "$targets"
            cargo -Vv
            "${RUSTC:-rustc}" -Vv
            xcodebuild -version
            printf '%s\n' "${RUSTFLAGS:-}" "${CARGO_ENCODED_RUSTFLAGS:-}" "${IPHONEOS_DEPLOYMENT_TARGET:-}" "${MACOSX_DEPLOYMENT_TARGET:-}"
        } > "$work/inputs"
        hash=$(shasum -a 256 < "$work/inputs")
        cache=$HOME/.cache/xenon-adblock/${hash%% *}
    fi
    if [ -n "$cache" ] && [ -f "$cache/$framework/Info.plist" ]; then
        # Each worktree gets an independent copy, even when it shares a volume with the cache.
        cp -R "$cache/$framework" "$work/"
    else
        set --
        for target in $targets; do
            cargo build --locked --release --manifest-path "$crate/Cargo.toml" \
                --target-dir .build/adblock --target "$target"
            set -- "$@" -library "$PWD/.build/adblock/$target/release/libadblock_ffi.a" -headers "$PWD/$crate/include"
        done
        xcodebuild -create-xcframework "$@" -output "$work/$framework"
        # Publish a complete directory in one rename. A concurrent winner keeps its nonempty directory.
        if [ -n "$cache" ] && mkdir -p "${cache%/*}" && staging=$(mktemp -d "${cache%/*}/.build.XXXXXX"); then
            cp -R "$work/$framework" "$staging/" &&
                perl -e 'rename $ARGV[0], $ARGV[1] or exit 1' "$staging" "$cache" ||
                [ -d "$cache" ] || echo "warning: Could not cache $framework" >&2
        fi
    fi
    if ! diff -qr "$work/$framework" "$output" >/dev/null 2>&1; then
        rm -rf "$output"
        mv "$work/$framework" "$output"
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

# Downloads the list at a manifest key and keeps the copy that passes: `counter` finds it well formed, with at least
# `minRules` rules. Development can go on with the last good copy, but a release never ships one: nothing says how old it
# is. The lists change daily, so the log and downloads.json say which bytes this build took.
accepted() { rules=$("$counter" "$1") && [ "$rules" -ge "$floor" ]; }
separator=
printf '[' >"$work/downloads.json"
download() {
    counter=$1 key=$2 saved=$3 rules=
    name=$(manifest "$key.name")
    address=$(manifest "$key.address")
    floor=$(manifest "$key.minRules") || { echo "error: $name needs minRules in scripts/third-party.json" >&2; exit 1; }
    if curl -q -fsSL --proto '=https' --retry 3 --retry-all-errors --max-time 30 -o "$work/list" "$address" &&
        accepted "$work/list"; then
        mv "$work/list" "$saved"
    else
        problem="has no valid download"
        [ -z "$rules" ] || problem="has a download with $rules rules, below its minimum of $floor"
        if [ "${CONFIGURATION:-}" = Release ]; then
            echo "error: $name $problem, and a release cannot use a cached copy" >&2
            exit 1
        elif accepted "$saved"; then
            echo "warning: Using cached $name, which $problem" >&2
        else
            echo "error: $name $problem, and no valid cached copy" >&2
            exit 1
        fi
    fi
    bytes=$(($(wc -c <"$saved")))
    sha256=$(shasum -a 256 <"$saved")
    sha256=${sha256%% *}
    echo "$name: $address, $bytes bytes, $rules rules, sha256 $sha256"
    /usr/bin/plutil -extract "$key" json -o "$work/entry" scripts/third-party.json
    /usr/bin/plutil -insert bytes -integer "$bytes" "$work/entry"
    /usr/bin/plutil -insert rules -integer "$rules" "$work/entry"
    /usr/bin/plutil -insert sha256 -string "$sha256" "$work/entry"
    { printf '%s' "$separator"; cat "$work/entry"; } >>"$work/downloads.json"
    separator=,
}

# The default lists ship offline. Runtime and build read the same catalog. Prints the number of rules in a valid list.
list_rules() {
    [ -s "$1" ] && LC_ALL=C awk '
        NR == 1 && !/^(!?\[Adblock[^]]*\]|! (Title|Checksum): .+)/ { exit }
        /^[[:space:]]*[^![:space:][]/ { rules++ }
        END { if (!rules) exit 1; print rules }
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
        node "$(dirname "$0")/check-filter-catalog.mjs" "$2"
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
            download list_rules "$key" "$cache/$id.txt"
            cp "$cache/$id.txt" "$file"
        fi
        list_rules "$file" >/dev/null || { echo "error: Invalid bundled $name" >&2; exit 1; }
    done
}

domain_rules() {
    [ -s "$1" ] && LC_ALL=C awk '
        /^[[:space:]]*($|#)/ { next }
        /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$/ { rules++; next }
        /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$/ { next }
        { bad = 1; exit }
        END { if (bad || !rules) exit 1; print rules }
    ' "$1"
}

bundle_adult_sites() {
    id=$(manifest adultSites.id 2>/dev/null) || return 0
    name=$(manifest adultSites.name)
    cache=.build/AdultSites
    file="$2/AdultSites.txt"
    if [ "$1" = --copy ]; then
        mkdir -p "$cache"
        download domain_rules adultSites "$cache/$id.txt"
        cp "$cache/$id.txt" "$file"
    fi
    domain_rules "$file" >/dev/null || { echo "error: Invalid bundled $name" >&2; exit 1; }
}
bundle_filters "$@"
bundle_adult_sites "$@"
if [ "$1" = --copy ]; then
    echo ']' >>"$work/downloads.json"
    mv "$work/downloads.json" "$2/FilterLists/downloads.json"
    exit 0
fi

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
