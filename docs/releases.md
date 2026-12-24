# Releases

How to ship a release. The release notes are in [`CHANGELOG.md`](../CHANGELOG.md).

## How to ship a release

Each release attaches the JACK2 prerequisite package and the signed,
notarized PiStomp Companion package. Install JACK2 first.

```bash
# 1. Build the jack2 fork package if the fork moved.
#    (Version suffix is fork-owner; v0.2.0 era tagged it "sastraxi",
#    newer releases tag "tfs" since the fork moved to TreefallSound.)
cd ../jack2 && ./build-macos-pkg.sh 1.9.22-tfs.N

# 2. Install JACK2 so the Companion package build can link against it.
sudo installer -pkg ../jack2/build/jack2-*.pkg -target /

# 3. Build the PiStomp Companion package.
cd ../pistomp-companion && ARCHS=arm64 ./jackbridge/installer/build-pkg.sh 0.X.0

# 4. In CHANGELOG.md, move the [Unreleased] entries under a new
#    "## [v0.X.0] - YYYY-MM-DD" heading and add its compare link.
#    Copy that section into release-notes.md.

# 5. Commit, tag, push, and create the release.
git add -A && git commit -m "v0.X.0: ..."
git tag v0.X.0 && git push origin main v0.X.0
gh release create v0.X.0 \
    --repo treefallsound/pistomp-companion \
    --title "PiStomp Companion v0.X.0 — ..." \
    --notes-file release-notes.md \
    ../jack2/build/jack2-*.pkg \
    jackbridge/installer/build/PiStompCompanion-0.X.0.pkg
```

Write each change into `CHANGELOG.md` under `[Unreleased]` when you make it,
not at release time.
