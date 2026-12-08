# Diskwise

Diskwise is a free, open-source macOS app and CLI that maps disk usage, says what each folder is and what deleting it costs, and cleans up selected items after safety checks. It is built for developers whose disks fill with build output, package caches, git worktrees and Docker data, and it also handles installers, old downloads, iOS backups and large old files.

Nothing about your disk leaves the Mac. The only network calls are the Sparkle update check, the signed rules feed and opt-in anonymous stats, and each can be turned off in Settings. The assistant runs on Apple's on-device model (macOS 26 with Apple Intelligence) and is hidden elsewhere.

Proposal and requirements: https://claude.ai/artifact/Hbc85MBZxqsWyveqCFDetx

## Requirements

Apple silicon Mac with macOS 14 or later. To build: Xcode 27 and `brew install xcodegen`.

## Layout

| Path | What |
| --- | --- |
| `Sources/DiskwiseCore` | Parallel scanner, rule engine and hard floor, safety checks, Docker split, cleaner and log, saved index, stats client |
| `Sources/DiskwiseCore/Resources/rules.json` | Classifier rules (bundled baseline; the same file is signed and published as the remote feed) |
| `Sources/diskwise-cli` | `diskwise` command line tool |
| `App` | SwiftUI app: treemap, largest items, by-cost and folder views, inspector, review sheet, settings, assistant |
| `Tests/DiskwiseCoreTests` | Swift Testing suite |
| `stats/` | Opt-in stats endpoint for Vercel (daily aggregates only); see `stats/README.md` |
| `packaging/` | Homebrew cask template |
| `scripts/release.sh` | Builds, signs, notarizes and packages a release into `dist/` |
| `scripts/rules-sign.swift` | Ed25519 signing for the rules feed |

## Develop

```sh
swift test                                    # core tests
swift run diskwise scan ~/code --top 30       # CLI scan
xcodegen generate && open Diskwise.xcodeproj  # app
```

The app never scans on launch. It shows the last saved scan, dated, until you press Rescan. For quick checks it accepts `-scanPath ~/code -viewMode Largest`, which counts as asking for a scan.

## Safety model

Every item carries a cost label (Free, Rebuild, Re-download, Loss). Before anything is removed the review sheet checks for uncommitted or unpushed worktree changes, running owner apps, hardlinked or cloned blocks (so it shows space actually freed), and items that vanished since the scan. Loss items go to the Trash and need typed confirmation, and every removal waits through a five-second cancel window. Dry runs execute the same plan as real runs, and everything is logged to `~/Library/Application Support/Diskwise/cleanup-log.jsonl`.

Rules live in `rules.json`, but some limits are in code and no rule can change them. System and personal data stores (Keychains, Mail, Messages, Photos libraries) are never offered, and nor is any folder that contains one. Rules downloaded from the feed can't touch the home folder's top level or Documents, Desktop, Pictures, Movies and Music, and can only move items to the Trash.

## CLI

```sh
diskwise scan [PATH] [--top N] [--json] [--save]
diskwise review PATH... [--json]     # safety checks for specific items
diskwise clean PATH... [--yes]       # dry run unless --yes
diskwise history [--json]            # cleanup log
```

## Release

1. **Signing.** Create a Developer ID Application certificate. Betas use a personal team; 1.0 moves to the organization team, keeping the same Sparkle and rules keys and the same bundle ID.
2. **Notarization.** Store credentials once: `xcrun notarytool store-credentials diskwise-notary --apple-id <apple-id> --team-id <TEAMID>`.
3. **Keys.** These must exist and be backed up:
   - the Sparkle EdDSA key, in the login Keychain (created with Sparkle's `generate_keys`);
   - the rules key, at `~/.config/diskwise/rules-signing.key`.
4. **Build.** Run `scripts/release.sh 0.1.0`. It writes the notarized DMG, CLI zip, `appcast.xml`, signed `rules.json`, `diskwise.rb` cask and `SHA256SUMS` to `dist/`.
5. **Publish.** Run `gh release create v0.1.0 dist/* --repo r3ddyarun/diskwise`, then copy `dist/diskwise.rb` into the `homebrew-diskwise` tap.

Without a Developer ID the script still builds an ad-hoc signed DMG for local testing, which Gatekeeper rejects on other Macs.

## Full Disk Access

macOS doesn't list apps under Full Disk Access by itself. Open System Settings > Privacy & Security > Full Disk Access, click **+**, choose Diskwise from Applications, switch it on and reopen the app. The permission is tied to that copy's signature, so grant it to the copy in `/Applications`, not a build folder.

## Licence

Apache-2.0. See `LICENSE` and `NOTICE`.
