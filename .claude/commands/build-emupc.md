---
description: Build EmuPC (normal), or an IPA to publish that can't be traced to the builder (release)
argument-hint: "[release] [--package-only] [--version=X.Y.Z --build=N]"
---
Build EmuPC with `tools/emupc-build.sh $ARGUMENTS`, in the background because it can take a long time.

- No argument: the normal build, `dist/EmuPC.ipa`.
- `release`: the IPA to publish, `dist/EmuPC-release.ipa`. Use this whenever the user says the
  build is for a release, for GitHub or for other people, even if they left the word out.
- Add `--package-only` only when the native libraries are already built and unchanged.
- The project file holds the version and build number of the last release. A new release raises
  both there first (`MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`, every occurrence);
  `--version=` and `--build=` override them for one build.

If it fails, show the error and fix the cause. If the release privacy check fails, never publish
that build, skip the check or hand over `dist/EmuPC.ipa` instead. Don't upload anything unless the
user asks. Finish with the path and size of the IPA, and for a release the privacy check's result.
