# Releasing

## Flow

- **devel** and pull requests: `flutter analyze` + offline tests (`ci` workflow).
  Releases are only cut from commits where it passed.
- **main**: only ever fast-forwarded from devel by `just release`; no workflow
  of its own, since every release tag is tested and built anyway.
- **tags** `vX.Y.Z-alpha.N`, `vX.Y.Z-beta.N`, `vX.Y.Z`: the `release` workflow
  builds signed per-ABI APKs (arm64-v8a, armeabi-v7a, x86_64) and a
  signed app bundle (`trames-X.Y.Z.aab`, for Google Play) and publishes
  them to Forgejo releases (alpha/beta as
  prereleases) with a changelog from the commit messages. In parallel the
  `web` job builds the web app and uploads it over SFTP to
  `/sites/trames.realac.ci` (secret `SSH_PRIVATE_KEY`). Live data comes
  from Tramite (`TRAMITE_URL` dart-define, default
  https://tramite.realac.ci), which browsers can read directly.

Start a release with `just`:

```bash
just release alpha          # ff main to devel, tag v1.0.0-alpha.1 (or alpha.N+1)
just release beta           # next beta of the same version
just release stable         # finish the version: v1.0.0
just release beta minor     # after a stable: start v1.1.0-beta.1 (major|minor|patch|X.Y.Z)
just promote stable         # tag current main as-is, e.g. ship the tested beta
```

The script refuses to go backwards (beta -> alpha of the same version), to tag
the same commit twice on one channel, to release unpushed devel commits, or to
release a commit whose `ci` workflow hasn't passed (it asks Forgejo; set
`FORGEJO_TOKEN` if the repo is private, `--no-ci-check` to skip). The release
workflow doesn't test again: it only builds and publishes.

## Versions

Nothing is committed for a release; `version:` in `pubspec.yaml` only matters
for local builds. CI derives:

- versionName: the tag without `v`
- versionCode: `commits on HEAD * 10 + channel` (alpha 1, beta 2, stable 3),
  always increasing because main only fast-forwards.

## One-time setup

1. Create the keystore (needs a JDK for `keytool`), and **back it up**: losing
   it means users must uninstall to get updates.

   ```bash
   just keystore
   ```

2. For local signed builds, create `android/key.properties` (gitignored):

   ```properties
   storeFile=upload.jks
   storePassword=...
   keyAlias=upload
   keyPassword=...
   ```

3. Add repository secrets in Forgejo (Settings -> Actions -> Secrets):

   | Secret | Value |
   |---|---|
   | `ANDROID_KEYSTORE_B64` | `base64 -w0 android/upload.jks` |
   | `ANDROID_KEYSTORE_PASSWORD` | store password |
   | `ANDROID_KEY_ALIAS` | `upload` |
   | `ANDROID_KEY_PASSWORD` | key password |
   | `SSH_PRIVATE_KEY` | key of the `pages` SFTP user (web deploy) |
   | `RELEASE_TOKEN` | optional: access token with `write:repository`, only if the automatic token can't create releases |
   | `PLAY_SERVICE_ACCOUNT_JSON` | contents of the Google Play service account JSON key (see below); without it the Play upload is skipped |

4. Make sure a runner with the `docker` label is available to the repository.

## Google Play

The `release` workflow uploads the app bundle with Gradle Play Publisher
(`tools/ci/play-publish.sh`):

| Tag | Play track | |
|---|---|---|
| `vX.Y.Z-alpha.N` | internal testing | available to internal testers right away |
| `vX.Y.Z-beta.N` | closed testing (API track `alpha`) | after Google's review |
| `vX.Y.Z` | production | full rollout after Google's review |

"What's new" (it-IT) is the same commit changelog as the Forgejo release, cut
to Play's 500 characters. The release name is the version.

One-time setup:

1. Google Cloud Console: enable the **Google Play Android Developer API**,
   create a service account, and download a JSON key for it.
2. Play Console -> Users and permissions: invite the service account's email
   with permission to release to testing tracks and production for this app.
3. Store the JSON key's contents as the `PLAY_SERVICE_ACCOUNT_JSON` secret.
4. Upload the first release by hand from the Play Console (the API can only
   create drafts until the app has been published once), and opt in to Play
   App Signing there. Uploading `upload.jks` as the app signing key keeps the
   Play builds and the Forgejo APKs update-compatible; with a Google-generated
   key they can't update each other.
