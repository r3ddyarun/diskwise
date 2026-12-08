# MacDisk

A native macOS app (and CLI) that maps disk usage, says what each folder is and what deleting it costs, and cleans up selected items after safety checks. Built for developers whose disks fill with build output, package caches, git worktrees and Docker data. Everything runs on the Mac; the assistant uses Apple's on-device Foundation Models.

Proposal and requirements: https://claude.ai/artifact/Hbc85MBZxqsWyveqCFDetx

## Layout

| Path | What |
| --- | --- |
| `Sources/MacDiskCore` | Scanner (fts, hardlink-aware), classifier rules, safety checks, cleaner and log |
| `Sources/macdisk-cli` | `macdisk` command line tool over the core |
| `App` | SwiftUI app: treemap, largest items, by-cost and folder views, inspector, review sheet, assistant |
| `Tests/MacDiskCoreTests` | Swift Testing suite (scanner, classifier, worktree safety, dry-run parity) |
| `project.yml` | XcodeGen spec for the app |
| `scripts/release.sh` | Builds, signs, notarizes and packages `dist/MacDisk-<version>.dmg` |

## Requirements

macOS 26 on Apple silicon, Xcode 27, `brew install xcodegen`.

## Develop

```sh
swift test                                  # core tests
swift run macdisk scan ~/code --top 30      # CLI scan
xcodegen generate && open MacDisk.xcodeproj # app
```

The app accepts launch arguments for quick checks: `-scanPath ~/code -viewMode Largest`.

## CLI

```sh
macdisk scan [PATH] [--top N] [--json]
macdisk review PATH... [--json]     # safety checks for specific items
macdisk clean PATH... [--yes]       # dry run unless --yes
macdisk history [--json]            # cleanup log (~/Library/Application Support/MacDisk/cleanup-log.jsonl)
```

## Distribute

The app ships outside the Mac App Store because sandboxing blocks Full Disk Access scanning and running `git`/`docker`. Other Macs will only open it if it is signed with a Developer ID and notarized:

1. Join the Apple Developer Program and create a **Developer ID Application** certificate (Xcode > Settings > Accounts > Manage Certificates).
2. Store notarization credentials once, using an app-specific password from appleid.apple.com:
   ```sh
   xcrun notarytool store-credentials macdisk-notary --apple-id <apple-id> --team-id <TEAMID>
   ```
3. Build: `scripts/release.sh 0.1.0`. Output in `dist/`: the notarized DMG, a signed CLI zip and `SHA256SUMS`.

Without a Developer ID the script still produces an ad-hoc signed DMG for local testing; Gatekeeper rejects it on other Macs.

Users need to grant Full Disk Access (System Settings > Privacy & Security) for a complete scan; the welcome screen links there.
