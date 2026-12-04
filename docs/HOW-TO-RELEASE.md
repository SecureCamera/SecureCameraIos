# How to Release

Pushing a `v*` tag triggers `.github/workflows/publish-release.yml`, which:

1. Builds the IPA (`fastlane build_release`) and publishes a GitHub Release with it attached.
   Publishing that release triggers `notify-release.yml`, which posts to Discord immediately.
2. Rebuilds and uploads to App Store Connect (`fastlane deploy`).
   It does **not** upload metadata or screenshots and does **not** submit for review.

## 1. Before merging

- [ ] Pick the new SemVer version (e.g. `1.5.0`). It must be higher than the latest `v*` tag.
      You do not edit the version or build number yourself; the release script does (step 3).
- [ ] Run the full test suite on a **physical device**. The Secure Enclave and file-protection tests
      (`HardwareEncryptionScheme*Tests`, `FileBasedSettingsDataSourceProtectionTests`) are skipped on the simulator.
- [ ] Run an App Store review readiness pass (the `appstore-review` Claude skill) on new features.

## 2. Merge to main

- [ ] Open a PR into `main` and wait for the "iOS Build and Test" check to pass (unit tests only).
- [ ] Merge, then update local `main`:

```bash
git checkout main && git pull
```

## 3. Run the release script (this prepares the release)

From an up-to-date, clean `main`:

```bash
scripts/promote_release.py X.Y.Z --dry-run   # optional: shows the change, edits nothing
scripts/promote_release.py X.Y.Z
```

The script, in this order:

1. Checks that tracked files are clean, you are on `main` and not behind `origin/main`, the tag does not exist,
   and the version is higher than the latest `v*` tag.
2. Sets `MARKETING_VERSION` to `X.Y.Z` and raises `CURRENT_PROJECT_VERSION` (the build number) by one,
   for the SnapSafe app target only.
3. Commits that change as "Release X.Y.Z (build N)".
4. Creates the annotated tag `vX.Y.Z` **on that commit**.

It never pushes. Commit first, then tag, because the workflow builds the tagged commit: a tag made before
the bump would build the old version and build number.

The build number is one number that only goes up, read from the repo, so releases cannot collide as long
as every release goes through the script.

## 4. Push (this starts the release)

Look at the commit and tag, then push both together:

```bash
git show --stat HEAD
git push --atomic origin main vX.Y.Z
```

- [ ] Watch the "Publish iOS Release" workflow; both jobs must succeed.

## 5. App Store Connect (manual)

- [ ] Wait for the build to finish processing.
- [ ] Answer the export compliance questions for the build (it shows "Missing Compliance" until you do).
      SnapSafe uses non-exempt encryption: answer yes, standard algorithms. `Snap-Safe-Info.plist`
      deliberately omits `ITSAppUsesNonExemptEncryption`: setting it without an
      `ITSEncryptionExportComplianceCode` makes the upload fail with error 90592, and the app has no
      approved encryption documentation code yet. If App Store Connect issues one, add both keys.
- [ ] Create the new version, enter "What's New" release notes, and select the build.
- [ ] Update screenshots if the UI changed.
- [ ] Submit for review; release once approved.

## Gotchas

- **Discord fires before the App Store upload.** The notification goes out when the GitHub Release is
  published at the end of job 1, even if job 2 later fails.
- **Retries need a new build number.** If job 2 fails after uploading, App Store Connect rejects a re-upload
  with the same build number, and the script refuses a version whose tag already exists. Release the fix as
  the next patch version (e.g. `1.5.1`); the script raises the build number for you.
- **The script is the only thing that bumps the build number.** A hand edit of the version or build
  number can collide with an upload already in App Store Connect.
- **A pushed release commit cannot be amended.** If you notice a mistake after pushing, release a new
  version instead of moving the tag.
- **Re-pushing a tag duplicates the release.** Deleting and re-pushing a tag creates another GitHub Release
  and another Discord post.
- **CI pins its Xcode version** (`xcode-select` step in the workflows). The shipped binary is built with that
  toolchain, not your local Xcode.
