# Aurum releases

This repository holds the release files of Aurum, a product of V² Group Pty. Ltd.
The source code is not here.

Download the DMG from the latest release.

## What a release holds

- The Mac app, as a DMG.
- `appcast.xml`, which the Mac app reads to update itself.
- The agent binaries for `linux-amd64`, `linux-arm64` and `darwin-arm64`.
- `agents.json` and `agents.json.sig`, which agents read to update themselves.

## Signing

Releases are signed with the key whose public half is in `update-public-key.txt`.
The DMG's signature is in `appcast.xml`. The signature of `agents.json` is in
`agents.json.sig`, and `agents.json` lists the SHA-256 of each agent binary.

The apps check these signatures themselves before installing anything.

## Publishing

Releases are published by an automated pipeline: a scheduled workflow checks for a new release about every five
minutes. The newest 30 are kept.

© 2026 V² Group Pty. Ltd. All rights reserved.
