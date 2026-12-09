# Sourced by build scripts. Picks the signing identity: GDAY_CODESIGN_IDENTITY when set, else a
# valid Apple Development certificate, else a local "Gday Meetings Local" certificate, else ad hoc.
# Keychain items carry a partition list as well as an access list. A team-signed app's partition
# is its Team ID, which survives rebuilds; an app without a Team ID (self-signed or ad hoc) gets
# its code hash, so every rebuild asks for the keychain password again even with a stable
# certificate. The local certificate still keeps privacy permissions across rebuilds.
gday_codesign_identity() {
    if [ -n "${GDAY_CODESIGN_IDENTITY:-}" ]; then printf '%s' "$GDAY_CODESIGN_IDENTITY"; return; fi
    local hash
    hash=$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | /usr/bin/awk '/"Apple Development: / { print $2; exit }')
    # A self-signed certificate is untrusted for policy checks but signs fine, so list without -v.
    [ -n "$hash" ] || hash=$(/usr/bin/security find-identity -p codesigning 2>/dev/null \
        | /usr/bin/awk '/"Gday Meetings Local"/ { print $2; exit }')
    printf '%s' "${hash:--}"
}
