#!/bin/sh
# Checks the commit in the current directory and publishes it as a GitHub release.
# Usage: publish.sh [--dry-run]
# Env: UPDATE_PUBLIC_KEY_FILE (required), LATEST_BUILD (default 0), GH_TOKEN, GH_REPO.
# Needs jq and OpenSSL 3 (LibreSSL cannot verify Ed25519).
set -eu

die() {
    printf 'publish: %s\n' "$1" >&2
    exit 1
}

# A regular file of the commit itself; a symlink could upload anything on the runner.
need_file() {
    [ ! -L "$1" ] || die "file is a symbolic link: $1"
    [ -f "$1" ] || die "missing file: $1"
}

# Prints $1 without surrounding white space.
trim() {
    s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# is_base64 <value> <length> <padding>
is_base64() {
    body=${1%"$3"}
    [ "${#1}" -eq "$2" ] && [ "${#body}" -eq $(($2 - ${#3})) ] || return 1
    case $body in *[!A-Za-z0-9+/]*) return 1 ;; esac
}

# verify <base64 signature> <message file>
verify() {
    printf '%s' "$1" | openssl base64 -d -A > "$tmp/sig"
    openssl pkeyutl -verify -pubin -inkey "$tmp/pub.pem" -rawin -in "$2" -sigfile "$tmp/sig" > /dev/null 2>&1
}

case $#:${1:-} in
    0:) dry_run= ;;
    1:--dry-run) dry_run=1 ;;
    *) die "usage: publish.sh [--dry-run]" ;;
esac

tmp=$(mktemp -d "${TMPDIR:-/tmp}/publish.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

# 1. The contents of the commit.
need_file release.json
err=$(jq -rs '
    def badname:
        if type != "string" or . == "" then "a file name is not a non-empty string"
        elif contains("/") then "file name contains a slash: \(@json)"
        elif startswith(".") then "file name starts with a dot: \(@json)"
        elif startswith("-") then "file name starts with a hyphen: \(@json)"
        elif test("\\A[A-Za-z0-9._+-]+\\z") | not then "file name has an unsupported character: \(@json)"
        else empty end;
    if length != 1 or (.[0] | type) != "object" then "release.json is not one JSON object"
    else .[0]
    | if .schema != 1 then "schema is not 1"
      elif (.version | type != "string" or (test("\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z") | not))
      then "version is not N.N.N"
      elif (.build | type != "number" or (tostring | test("\\A[1-9][0-9]{0,14}\\z") | not))
      then "build is not a positive integer"
      elif .tag != "v\(.version)-\(.build)" then "tag is not v\(.version)-\(.build)"
      elif (.title | type != "string" or . == "") then "title is missing"
      elif (.files | type) != "array" then "files is not a list"
      elif [.notes, .files[] | badname] != [] then [.notes, .files[] | badname][0]
      elif (.files | length != (unique | length)) then "files names a file twice"
      elif (.files | index("agents.json") | not) then "files lacks agents.json"
      elif (.files | index("agents.json.sig") | not) then "files lacks agents.json.sig"
      elif (.files | index("appcast.xml") | not) then "files lacks appcast.xml"
      else [.files[] | select(endswith(".dmg"))] | length
          | if . != 1 then "files must hold exactly one .dmg, found \(.)" else empty end
      end
    end
' release.json 2> /dev/null) || die "release.json is not valid JSON"
[ -z "$err" ] || die "$err"

tag=$(jq -r .tag release.json)
build=$(jq -r .build release.json)
title=$(jq -r .title release.json)
notes=$(jq -r .notes release.json)
jq -r '.files[]' release.json > "$tmp/files"
dmg=$(grep '\.dmg$' "$tmp/files")

latest=${LATEST_BUILD:-0}
case $latest in *[!0-9]*) die "LATEST_BUILD is not a number" ;; esac
[ "$build" -gt "$latest" ] || die "build $build is not higher than the latest published build $latest"

need_file "$notes"
# From here on "$@" is the list of files to upload.
set --
while IFS= read -r f; do
    need_file "$f"
    set -- "$@" "$f"
done < "$tmp/files"
for entry in * .[!.]* ..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    case $entry in .git | release.json | "$notes") continue ;; esac
    grep -qxF -e "$entry" "$tmp/files" || die "unexpected file: $entry"
done

# 2. Signatures, against the public key given by the workflow.
openssl pkeyutl -help 2>&1 | grep -q -e -rawin || die "this openssl cannot verify Ed25519; OpenSSL 3 is needed"
[ -f "${UPDATE_PUBLIC_KEY_FILE:-}" ] || die "UPDATE_PUBLIC_KEY_FILE does not name a file"
key=$(trim "$(cat "$UPDATE_PUBLIC_KEY_FILE")")
is_base64 "$key" 44 '=' || die "the public key is not the base64 of 32 bytes"
{
    printf '\060\052\060\005\006\003\053\145\160\003\041\000' # DER header of an Ed25519 public key
    printf '%s' "$key" | openssl base64 -d -A
} > "$tmp/pub.der"
openssl pkey -pubin -inform DER -in "$tmp/pub.der" -out "$tmp/pub.pem" 2> /dev/null ||
    die "openssl cannot read the public key"

sig=$(trim "$(cat agents.json.sig)")
{ printf 'AURUM-AGENT-UPDATE-1\n'; cat agents.json; } > "$tmp/agents.msg"
{ is_base64 "$sig" 88 '==' && verify "$sig" "$tmp/agents.msg"; } ||
    die "agents.json.sig does not verify agents.json"

# The signed manifest must describe this release and these files.
err=$(jq -r --slurpfile r release.json '
    if .build != $r[0].build then "agents.json build is not \($r[0].build)"
    elif .version != $r[0].version then "agents.json version is not \($r[0].version)"
    elif (.assets | (type != "array" and type != "object") or length == 0) then "agents.json lists no assets"
    else empty end
' agents.json 2> /dev/null) || die "agents.json is not a JSON object"
[ -z "$err" ] || die "$err"
jq -r '.assets[] | "\(.size) \(.sha256) \(.url | split("/") | last)"' agents.json > "$tmp/assets" 2> /dev/null ||
    die "agents.json has an asset without a url"
while read -r size sum name; do
    grep -qxF -e "$name" "$tmp/files" || die "agents.json names a file not in files: $name"
    [ "$size" = "$(($(wc -c < "$name")))" ] || die "agents.json size does not match $name"
    hash=$(openssl dgst -sha256 -r < "$name")
    [ "$sum" = "${hash%% *}" ] || die "agents.json sha256 does not match $name"
done < "$tmp/assets"

# Prints the number of enclosures outside comments and CDATA, then url and signature of the last one,
# then 1 when there is a sparkle:version (element or attribute) and each one equals the build.
awk -v build="$build" '
    function version(v) { gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", v); seen = 1; if (v != build) bad = 1 }
    { doc = doc $0 "\n" }
    END {
        while (1) {
            c = index(doc, "<!--"); d = index(doc, "<![CDATA[")
            if (c && (!d || c < d)) { s = c; e = "-->" } else if (d) { s = d; e = "]]>" } else break
            out = out substr(doc, 1, s - 1) " "
            doc = substr(doc, s + 4)
            p = index(doc, e)
            if (!p) { doc = ""; break }
            doc = substr(doc, p + length(e))
        }
        doc = out doc
        rest = doc
        while (match(rest, /<sparkle:version>[^<]*<\/sparkle:version>/)) {
            version(substr(rest, RSTART + 17, RLENGTH - 35))
            rest = substr(rest, RSTART + RLENGTH)
        }
        while (match(doc, /<enclosure[ \t\r\n\/>]/)) {
            n++
            doc = substr(doc, RSTART + 10)
        }
        while (match(doc, /^[ \t\r\n]+[^ \t\r\n=\/>]+[ \t\r\n]*=[ \t\r\n]*("[^"]*"|\047[^\047]*\047)/)) {
            a = substr(doc, 1, RLENGTH); doc = substr(doc, RLENGTH + 1)
            eq = index(a, "=")
            name = substr(a, 1, eq - 1); gsub(/[ \t\r\n]/, "", name)
            value = substr(a, eq + 1); sub(/^[ \t\r\n]+/, "", value)
            attr[name] = substr(value, 2, length(value) - 2)
        }
        print n + 0
        print attr["url"]
        print attr["sparkle:edSignature"]
        if ("sparkle:version" in attr) version(attr["sparkle:version"])
        print (seen && !bad) ? 1 : 0
    }
' appcast.xml > "$tmp/enclosure"
{ read -r count; read -r url; read -r sig; read -r same_version; } < "$tmp/enclosure" || die "cannot read the appcast enclosure"
[ "$count" -eq 1 ] || die "appcast.xml must hold exactly one enclosure, found $count"
case $url in
    */"$tag/$dmg") ;;
    *) die "appcast enclosure url does not end with /$tag/$dmg" ;;
esac
[ "$same_version" -eq 1 ] || die "appcast sparkle:version is not $build"
is_base64 "$sig" 88 '==' || die "appcast enclosure has no valid sparkle:edSignature"
verify "$sig" "$dmg" || die "appcast signature does not verify $dmg"

# 3. Publish.
if [ -n "$dry_run" ]; then
    echo "would publish $tag: $# files"
    exit 0
fi
# A failing view means there is no release yet. A draft is left by an interrupted upload.
if draft=$(gh release view "$tag" --json isDraft --jq .isDraft 2> /dev/null); then
    case $draft in
        false)
            echo "already published"
            exit 0
            ;;
        true) gh release delete "$tag" --yes ;;
    esac
fi
gh release create "$tag" "$@" --title "$title" --notes-file "$notes" --latest
