# iContainer + SideStore updates

After this change is pushed to the default branch, a successful build publishes
`LiveContainer+SideStore.ipa` to a versioned GitHub release and then updates:

https://github.com/lovantac009988-afk/iContainer/releases/download/icontainer-source/icontainer-source.json

The bundled SideStore uses this URL as its default source through
`SideStoreSource_hook_altStoreSourceURL`. Settings → “Cập nhật iContainer” opens
the bundled SideStore; use My Apps to check/install updates. Existing SideStore
databases may retain the old source: add the URL in Sources once if necessary.
Install/update the
iContainer + SideStore entry using the same Apple account and keep extensions.
Do not delete the existing app. If the existing installation is not associated
with this source, install its entry once to associate it.

The source URL becomes available only after the first successful publication.
The repository and release assets must be public for SideStore to download them.
Pushes to the default branch publish automatically; pull requests only build.
Manual builds publish when “Create a nightly release” is selected.

Each build receives a unique CFBundleVersion; the source reads the actual bundle
ID, version, build number and size from the finished IPA. Bundle ID is preserved.
IPA URLs are immutable per run/attempt. The existing macOS runner and Xcode
configuration are retained; the `xcode-27` runner must be online.

The older upstream source workflow does not manage this separate source URL.
