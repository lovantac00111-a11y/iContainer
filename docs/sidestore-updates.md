# Downloading iContainer builds

Default builds upload IPA files to GitHub Actions Artifacts.

1. Open Actions → Xcode - Build and select a successful run.
2. Under Artifacts, download `LiveContainer+SideStore.ipa`.
3. Extract the downloaded ZIP to obtain the IPA.
4. Install over the existing app with the same Apple account and bundle ID,
   keeping required extensions. Do not delete the existing app.

Pushes, pull requests and default manual runs build and upload artifacts only.
No source URL is required to download artifacts. The existing xcode-27 runner
and Xcode configuration are retained.

## Optional release publication

When starting a manual run, enable “Publish IPA and SideStore source to Releases
(optional)” only if you want to publish a release. This updates:

https://github.com/lovantac009988-afk/iContainer/releases/download/icontainer-source/icontainer-source.json

Artifacts-only builds do not update that source. The built-in SideStore's custom
update source requires a separately published, publicly accessible JSON and IPA.
Downloading an Actions artifact is separate from SideStore refresh/signing.
