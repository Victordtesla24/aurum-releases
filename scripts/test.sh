#!/bin/sh
# Tests publish.sh --dry-run against fixtures signed with a throwaway Ed25519 key.
# PUBLISH_SHELL selects the shell that runs publish.sh (default: sh).
set -eu

publish=$(cd "$(dirname "$0")" && pwd)/publish.sh
builds=${publish%/*}/builds.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/aurum-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

tag=v0.1.0-17
dmg=Aurum-0.1.0.dmg
good=$work/good
dir=$work/case
total=0
failed=0

openssl genpkey -algorithm ed25519 -out "$work/key.pem"
openssl genpkey -algorithm ed25519 -out "$work/other.pem"
openssl pkey -in "$work/key.pem" -pubout -outform DER | tail -c 32 | openssl base64 -A > "$work/pub.txt"

# sign <private key> <message file>: prints the base64 signature
sign() {
    openssl pkeyutl -sign -inkey "$1" -rawin -in "$2" -out "$work/sig.bin"
    openssl base64 -A -in "$work/sig.bin"
}

sign_agents() {
    { printf 'AURUM-AGENT-UPDATE-1\n'; cat "$dir/agents.json"; } > "$work/msg"
    { printf '  '; sign "$1" "$work/msg"; printf ' \n\n'; } > "$dir/agents.json.sig"
}

# enclosure <signature> [url tag]
enclosure() {
    printf '<enclosure url="https://example.invalid/releases/download/%s/%s" sparkle:edSignature="%s" length="1" type="application/octet-stream"/>\n' \
        "${2:-$tag}" "$dmg" "$1"
}

appcast() {
    {
        printf '<?xml version="1.0"?>\n<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n<channel><item>\n'
        printf '<sparkle:version>%s</sparkle:version>\n' "${sparkle:-17}"
        cat
        printf '</item></channel></rss>\n'
    } > "$dir/appcast.xml"
}

edit() {
    jq "$1" "$dir/release.json" > "$work/json"
    cp "$work/json" "$dir/release.json"
}

dir=$good
mkdir "$dir"
cat > "$dir/release.json" <<JSON
{"schema": 1, "tag": "$tag", "title": "Aurum 0.1.0 (17)", "version": "0.1.0", "build": 17,
 "commit": "0123456789abcdef0123456789abcdef01234567", "notes": "notes.md",
 "files": ["$dmg", "appcast.xml", "aurum-agent-linux-amd64", "aurum-agent-linux-arm64",
           "aurum-agent-darwin-arm64", "agents.json", "agents.json.sig"]}
JSON
for f in notes.md "$dmg" aurum-agent-linux-amd64 aurum-agent-linux-arm64 aurum-agent-darwin-arm64; do
    printf 'fixture %s\n' "$f" > "$dir/$f"
done
assets='[]'
for f in aurum-agent-linux-amd64 aurum-agent-linux-arm64 aurum-agent-darwin-arm64; do
    hash=$(openssl dgst -sha256 -r < "$dir/$f")
    assets=$(printf '%s' "$assets" | jq -c --arg u "https://example.invalid/releases/download/$tag/$f" \
        --argjson s "$(wc -c < "$dir/$f")" --arg h "${hash%% *}" '. + [{url: $u, size: $s, sha256: $h}]')
done
printf '{"version":"0.1.0","build":17,"assets":%s}\n' "$assets" > "$dir/agents.json"
sign_agents "$work/key.pem"
dmgsig=$(sign "$work/key.pem" "$dir/$dmg")
enclosure "$dmgsig" | appcast

fresh() {
    dir=$work/case
    rm -rf "$dir"
    cp -R "$good" "$dir"
}

# run [arguments]: runs publish.sh in $dir
run() {
    status=0
    (cd "$dir" && UPDATE_PUBLIC_KEY_FILE="$work/pub.txt" LATEST_BUILD="${latest:-16}" TMPDIR="$work" \
        "${PUBLISH_SHELL:-sh}" "$publish" "$@") > "$work/out" 2> "$work/err" || status=$?
}

report() {
    total=$((total + 1))
    if [ "$1" = ok ]; then
        printf 'ok     %s\n' "$2"
    else
        failed=$((failed + 1))
        printf 'FAILED %s (exit %s, out: %s, err: %s)\n' "$2" "$status" "$(cat "$work/out")" "$(cat "$work/err")"
    fi
}

# refuses <case name> <exact message> [argument]
refuses() {
    run "${3:---dry-run}"
    if [ "$status" -ne 0 ] && [ "$(cat "$work/err")" = "publish: $2" ] && [ ! -s "$work/out" ]; then
        report ok "$1"
    else
        report bad "$1"
    fi
}

fresh
run --dry-run
if [ "$status" -eq 0 ] && [ "$(cat "$work/out")" = "would publish $tag: 7 files" ] && [ ! -s "$work/err" ]; then
    report ok "good fixture passes"
else
    report bad "good fixture passes"
fi

fresh
{
    printf '<description><![CDATA[<enclosure url="x"/>]]></description>\n<!-- <enclosure/> -->\n'
    printf "<enclosure\n  sparkle:edSignature='%s'\n  url='https://example.invalid/%s/%s' />\n" "$dmgsig" "$tag" "$dmg"
} | appcast
run --dry-run
if [ "$status" -eq 0 ] && [ "$(cat "$work/out")" = "would publish $tag: 7 files" ]; then
    report ok "multi-line, single-quoted enclosure beside CDATA and a comment passes"
else
    report bad "multi-line, single-quoted enclosure beside CDATA and a comment passes"
fi

fresh; edit '.schema = 2'; refuses "wrong schema" "schema is not 1"
fresh; edit '.version = "0.1"'; refuses "version not N.N.N" "version is not N.N.N"
fresh; edit '.build = 0'; refuses "build not positive" "build is not a positive integer"
fresh; edit '.build = "17"'; refuses "build not a number" "build is not a positive integer"
fresh; edit '.tag = "v0.1.0-18"'; refuses "tag mismatch" "tag is not v0.1.0-17"
fresh; latest=17; refuses "build not higher than LATEST_BUILD" "build 17 is not higher than the latest published build 17"; latest=
fresh; rm "$dir/aurum-agent-linux-arm64"; refuses "missing file" "missing file: aurum-agent-linux-arm64"
fresh; rm "$dir/notes.md"; refuses "missing notes" "missing file: notes.md"
fresh; edit '.files += ["sub/tool"]'; refuses "file name with a slash" 'file name contains a slash: "sub/tool"'
fresh; edit '.files += [".hidden"]'; refuses "file name with a leading dot" 'file name starts with a dot: ".hidden"'
fresh; edit '.files += ["--draft"]'; refuses "file name like an option" 'file name starts with a hyphen: "--draft"'
fresh; edit '.files += ["a#b"]'; refuses "file name with a gh label mark" 'file name has an unsupported character: "a#b"'
fresh; rm "$dir/aurum-agent-linux-amd64"; ln -s "$work/pub.txt" "$dir/aurum-agent-linux-amd64"
refuses "symbolic link as a file" "file is a symbolic link: aurum-agent-linux-amd64"
for name in agents.json agents.json.sig appcast.xml; do
    fresh; edit ".files -= [\"$name\"]"; refuses "files lacks $name" "files lacks $name"
done
fresh; edit ".files -= [\"$dmg\"]"; refuses "no dmg" "files must hold exactly one .dmg, found 0"
fresh; edit '.files += ["Other.dmg"]'; refuses "two dmg files" "files must hold exactly one .dmg, found 2"
fresh; printf ' ' >> "$dir/agents.json"; refuses "tampered agents.json" "agents.json.sig does not verify agents.json"
fresh; sign_agents "$work/other.pem"; refuses "agents signed with another key" "agents.json.sig does not verify agents.json"
fresh; enclosure "$(sign "$work/other.pem" "$dir/$dmg")" | appcast
refuses "dmg signed with another key" "appcast signature does not verify $dmg"
fresh; printf 'x' >> "$dir/$dmg"; refuses "tampered dmg" "appcast signature does not verify $dmg"
fresh; enclosure "$dmgsig" v0.1.0-16 | appcast
refuses "enclosure url with the wrong tag" "appcast enclosure url does not end with /$tag/$dmg"
fresh; { enclosure "$dmgsig"; enclosure "$dmgsig"; } | appcast
refuses "two enclosures" "appcast.xml must hold exactly one enclosure, found 2"
fresh; { printf '<!--\n'; enclosure "$dmgsig"; printf -- '-->\n'; } | appcast
refuses "enclosure only in a comment" "appcast.xml must hold exactly one enclosure, found 0"
fresh; enclosure "" | appcast
refuses "enclosure without a signature" "appcast enclosure has no valid sparkle:edSignature"
fresh; refuses "misspelled --dry-run" "usage: publish.sh [--dry-run]" --dryrun

# agents <jq filter>: changes agents.json and signs it again
agents() {
    jq "$1" "$dir/agents.json" > "$work/json"
    cp "$work/json" "$dir/agents.json"
    sign_agents "$work/key.pem"
}

a=aurum-agent-linux-amd64
fresh; agents '.build = 16'; refuses "manifest build differs" "agents.json build is not 17"
fresh; agents '.version = "0.1.1"'; refuses "manifest version differs" "agents.json version is not 0.1.0"
fresh; agents '.assets = []'; refuses "manifest without assets" "agents.json lists no assets"
fresh; agents '.assets[0].sha256 = ("0" * 64)'; refuses "asset sha256 differs" "agents.json sha256 does not match $a"
fresh; agents '.assets[0].size += 1'; refuses "asset size differs" "agents.json size does not match $a"
fresh; agents '.assets[0].url = "https://example.invalid/x/other"'
refuses "asset not in files" "agents.json names a file not in files: other"
fresh; sparkle=16; enclosure "$dmgsig" | appcast; sparkle=
refuses "sparkle:version differs" "appcast sparkle:version is not 17"
fresh; printf x > "$dir/extra.sh"; refuses "unexpected file" "unexpected file: extra.sh"
fresh; mkdir -p "$dir/.github/workflows"; refuses "unexpected .github folder" "unexpected file: .github"
fresh; mkdir "$dir/.git"; run --dry-run
if [ "$status" -eq 0 ]; then report ok ".git folder is allowed"; else report bad ".git folder is allowed"; fi

# A stub gh that records its arguments and answers "release view" as GH_STATE says.
mkdir "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$GH_LOG"
[ "$1 $2" = "release view" ] || exit 0
case $GH_STATE in
    draft) echo true ;;
    published) echo false ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"
PATH=$work/bin:$PATH
GH_LOG=$work/gh.log
export GH_LOG GH_STATE

view="release view $tag --json isDraft --jq .isDraft"
create="release create $tag $dmg appcast.xml aurum-agent-linux-amd64 aurum-agent-linux-arm64 aurum-agent-darwin-arm64 agents.json agents.json.sig --title Aurum 0.1.0 (17) --notes-file notes.md --latest"

# publishes <case name> <GH_STATE> <expected gh calls>
publishes() {
    fresh
    : > "$GH_LOG"
    GH_STATE=$2
    run
    if [ "$status" -eq 0 ] && [ "$(cat "$GH_LOG")" = "$3" ]; then
        report ok "$1"
    else
        report bad "$1"
    fi
}

publishes "no release yet: create once" none "$view
$create"
publishes "draft: delete, then create" draft "$view
release delete $tag --yes
$create"
publishes "already published: no create" published "$view"

# builds <case name> <subcommand> <tags> <expected output, sorted>
builds() {
    status=0
    printf '%s' "$3" | "${PUBLISH_SHELL:-sh}" "$builds" "$2" > "$work/out" 2> "$work/err" || status=$?
    if [ "$status" -eq 0 ] && [ "$(sort "$work/out")" = "$4" ]; then
        report ok "$1"
    else
        report bad "$1"
    fi
}

other='nightly
v1.2.3
v1.2.3-999-rc
x-v1.2.3-999
'
many=$(i=1; while [ "$i" -le 32 ]; do printf 'v0.1.0-%d\n' "$i"; i=$((i + 1)); done)
builds "newest: no tags" newest "" 0
builds "newest: only other tags" newest "$other" 0
builds "newest: mixed tags" newest "v0.1.0-9
${other}v0.1.0-100
v0.2.0-20
" 100
builds "prune-list: 32 releases and other tags" prune-list "$other$many
" "v0.1.0-1
v0.1.0-2"
builds "prune-list: 30 releases" prune-list "$(printf '%s\n' "$many" | sed -n '3,$p')
" ""

printf '%d cases, %d failed\n' "$total" "$failed"
[ "$failed" -eq 0 ]
