---
title: Stable local code signing
date: 2026-12-08
status: implemented
---

# Stable local code signing

## Problem

Each `make install-macos` asked for the login keychain password once per saved provider key. Builds were signed ad hoc, so the app's designated requirement was the build's code hash; "Always Allow" trusted only that build.

## User Intention

"can this only show once? does it mean we will need to store all secrets in the same item? right now it pops up too often, 3 for me."

Follow-up, 2026-12-09: "why is this still poping up every time I install macos builds? aren't we using a stable identity now?" After creating an Apple Development certificate in Xcode: "please check and use this one for your install macos" and "we should have a .env file or something local to put the configured cert".

## Implemented solution

- `apps/client-macos-swift/scripts/codesign-identity.sh` picks the signing identity: `GDAY_CODESIGN_IDENTITY` when set, else a local certificate named "Gday Meetings Local", else ad hoc.
- `build-macos.sh` and `preview-macos.sh` sign with it.
- The user created the self-signed code-signing certificate in Keychain Access.
- 2026-12-09: the helper reads `GDAY_CODESIGN_IDENTITY` from the environment, then from the app's ignored `.env` (only that key, so API keys stay out of the build). Without it, the helper uses a valid Apple Development certificate, then the local certificate, then ad hoc. When more than one Apple Development certificate is valid, the build stops and asks for `GDAY_CODESIGN_IDENTITY`. The certificate name's parenthesized code is a personal ID, which can differ from the Team ID, so the helper doesn't try to group certificates by team. `build-macos.sh` and `preview-macos.sh` take the identity in a separate assignment so that failure stops the build.
- This Mac's `.env` names the new Apple Development certificate (personal team).

## Reasoning

A stable certificate makes the designated requirement "bundle identifier and certificate leaf", which stays the same across rebuilds, so keychain access and privacy permissions persist. Merging the keys into one keychain item would still prompt after every install and would change key storage to work around signing. The data protection keychain needs a team-signed app with entitlements, which this Mac lacks. The self-signed certificate reports `CSSMERR_TP_NOT_TRUSTED` for policy checks but signs and verifies, so the helper lists identities without `-v`.

**Superseded expectation (2026-12-09).** The stable certificate fixes only the access list. Each login keychain item also has a partition list. An app with a Team ID gets the partition `teamid:<ID>`; an app without one, self-signed or ad hoc, gets `cdhash:<hash>`. Inspection with `security dump-keychain -a` showed the provider key's access list already trusts the stable requirement, while its partition list holds only code hashes, the newest being the installed build's. Each install therefore still asks once per key. An Apple Development certificate, available from a free personal team in Xcode, gives a stable `teamid:` partition. The user created one in Xcode after the two earlier ones expired.

Picking the first valid Apple Development certificate could switch teams silently, for example to an employer's team, and the prompts would return. Naming the certificate in `.env` fixes the choice. Stopping when several certificates match prevents a silent guess.

## Technical debt

None. CI and machines without the certificate keep ad hoc signing.

## Notes

- Verified: a test binary signed and passed `codesign --verify --strict`; the release build's requirement is `identifier "com.gdaymeetings.macos" and certificate leaf = H"71279c…"`.
- Observed: prompts continue after every install with the local certificate, as explained above. Of three provider key items, one trusts the stable requirement; the other two trust one old code hash each.
- After renewing the Apple Development certificate: the next install asks once per key (choose Always Allow), which adds the Team ID partition; later installs should not ask. Privacy permissions ask once more because the requirement changes.

- Release build signed with the Apple Development certificate: `codesign --verify --strict` passes, and the requirement is `anchor apple generic` with the certificate's common name, so the keychain partition is the Team ID. `make install-macos` built in 234 seconds; it then waited about 10 minutes for another session's `swift test` to release `.build`.
- Codex review (gpt-6-astra, high), log `/tmp/codex-review-summary-signing-1796777706.log`: it confirmed the partition diagnosis against Apple's Security source (`securityd/src/clientid.cpp`, `acls.cpp`). One P2: with several teams, the first certificate could change between builds. Accepted and fixed as described above. No findings in the search wording.
- Mocked checks: two certificates stop with a message; one is used; no Apple Development certificate falls back to the local certificate; the environment variable overrides `.env`; `.env` is found from any working directory.

## Time spent

About 15 minutes, plus a 4.5-minute release build. Follow-up: diagnosis about 10 minutes, Codex review about 5 minutes, `.env` setting and fixes about 10 minutes, install 4 minutes plus a 10-minute wait for the shared build folder.
