# Review log — Release v1.0.0

## Pre-publication secret scan (lead)
- gitleaks (13 commits): no leaks. A grep for keys, tokens, PINs and keystores: nothing.
- Exposed but accepted by the user: the commit author email, and `armin@192.168.0.233` in the deploy-skill SUMMARY.

## Deviations reported by implementers (input to round 1)
- WP1:
  - `--dry-run` warns instead of failing on the repo/key checks and never edits.
  - apksigner is required (the APK has no v1 signature).
  - One unpushed "Release vX.Y.Z" commit is allowed, so a run can be resumed.
  - minor/patch must be < 100.
- WP2:
  - The NetworkManager check runs before the packages.
  - Only missing packages are installed.
  - The PIN is shown once in the final summary.
  - dpkg arch must be arm64. Exit 3 = uninstall finished with failures.
- WP3:
  - README gained "What is this?" and "Quick start" (user request).

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| O1 | minor | scripts/release.sh:315 | Universal APK carries x86_64 (55 MB); ARM-only build is ~36 MB | OPEN |
| R1 | minor | frontend/assets/fonts, design/fonts, LICENSE | The bundled OFL fonts ship without the OFL notice and license text | OPEN |
| R2 | minor | README.md:118 | Says `--yes` is required when piped; the script prompts on /dev/tty | OPEN |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=FAIL
Fixes before round 2: O1 (APK built for android-arm and android-arm64, 35.4 MB), R1 (OFL texts in the repo, design/fonts/README.md, a README License line, bundled in the APK and registered in LicenseRegistry), R2 (README uninstall wording).

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| O1 | minor | scripts/release.sh | Universal APK | FIXED (round 2) |
| R1 | minor | fonts | OFL notices | FIXED (round 2) |
| R2 | minor | README | Uninstall wording | FIXED (round 2) |
| R3 | minor | release.sh, build.gradle.kts, docs | The plugin .so files for x86_64 stay in the APK without libflutter, so the app would crash on x86_64 (the verifier's listing showed ARM only; the implementer is checking with unzip) | OPEN |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=PASS
Fix before round 3: R3 (release-only jniLibs excludes for lib/x86 and lib/x86_64 via the AGP variant API; the APK has ARM libs only, 35.2 MB; debug keeps x86_64; docs updated).

## Round 3
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R3 | minor | build.gradle.kts, docs | Partial x86_64 ABI folder in the APK | FIXED (round 3) |
No new findings.
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
