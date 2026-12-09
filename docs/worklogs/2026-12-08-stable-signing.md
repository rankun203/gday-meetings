---
title: Stable local code signing
date: 2026-12-08
status: implemented; partition fix needs a renewed Apple Development certificate
---

# Stable local code signing

## Problem

Each `make install-macos` asked for the login keychain password once per saved provider key. Builds were signed ad hoc, so the app's designated requirement was the build's code hash; "Always Allow" trusted only that build.

## User Intention

"can this only show once? does it mean we will need to store all secrets in the same item? right now it pops up too often, 3 for me."

Follow-up, 2026-12-09: "why is this still poping up every time I install macos builds? aren't we using a stable identity now?"

## Implemented solution

- `apps/client-macos-swift/scripts/codesign-identity.sh` picks the signing identity: `GDAY_CODESIGN_IDENTITY` when set, else a local certificate named "Gday Meetings Local", else ad hoc.
- `build-macos.sh` and `preview-macos.sh` sign with it.
- The user created the self-signed code-signing certificate in Keychain Access.
- 2026-12-09: the helper now prefers a valid Apple Development certificate, then the local certificate, then ad hoc.

## Reasoning

A stable certificate makes the designated requirement "bundle identifier and certificate leaf", which stays the same across rebuilds, so keychain access and privacy permissions persist. Merging the keys into one keychain item would still prompt after every install and would change key storage to work around signing. The data protection keychain needs a team-signed app with entitlements, which this Mac lacks. The self-signed certificate reports `CSSMERR_TP_NOT_TRUSTED` for policy checks but signs and verifies, so the helper lists identities without `-v`.

**Superseded expectation (2026-12-09).** The stable certificate fixes only the access list. Each login keychain item also has a partition list. An app with a Team ID gets the partition `teamid:<ID>`; an app without one, self-signed or ad hoc, gets `cdhash:<hash>`. Inspection with `security dump-keychain -a` showed the provider key's access list already trusts the stable requirement, while its partition list holds only code hashes, the newest being the installed build's. Each install therefore still asks once per key. An Apple Development certificate, available from a free personal team in Xcode, gives a stable `teamid:` partition. The user's two Apple Development certificates have expired.

## Technical debt

None. CI and machines without the certificate keep ad hoc signing.

## Notes

- Verified: a test binary signed and passed `codesign --verify --strict`; the release build's requirement is `identifier "com.gdaymeetings.macos" and certificate leaf = H"71279c…"`.
- Observed: prompts continue after every install with the local certificate, as explained above. Of three provider key items, one trusts the stable requirement; the other two trust one old code hash each.
- After renewing the Apple Development certificate: the next install asks once per key (choose Always Allow), which adds the Team ID partition; later installs should not ask. Privacy permissions ask once more because the requirement changes.

## Time spent

About 15 minutes, plus a 4.5-minute release build. Follow-up diagnosis: about 10 minutes.
