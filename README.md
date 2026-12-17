# SlowKiller

Menubar app that shows memory/swap at a glance and lets you quit memory- or CPU-hungry apps in one click.

- `./build.sh` — dev build to `~/Applications`
- `SIGN_ID="Developer ID Application: ..." ./release.sh` — universal, notarized DMG in `dist/`

Not Mac App Store compatible: it needs to signal other processes, which the App Sandbox forbids.
