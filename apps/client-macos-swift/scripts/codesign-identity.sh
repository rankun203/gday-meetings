# Sourced by build scripts. Picks the signing identity: GDAY_CODESIGN_IDENTITY from the environment
# or from this app's ignored .env, else the only valid Apple Development certificate, else a local
# "Gday Meetings Local" certificate, else ad hoc.
# Keychain items carry a partition list as well as an access list. A team-signed app's partition
# is its Team ID, which survives rebuilds; an app without a Team ID (self-signed or ad hoc) gets
# its code hash, so every rebuild asks for the keychain password again even with a stable
# certificate. The local certificate still keeps privacy permissions across rebuilds.
gday_codesign_identity() {
    local configured="${GDAY_CODESIGN_IDENTITY:-}"
    # Read only this key; the .env file also holds API keys that builds should not see.
    local env_file
    env_file="$(dirname "${BASH_SOURCE[0]}")/../.env"
    if [ -z "$configured" ] && [ -f "$env_file" ]; then
        configured=$(/usr/bin/sed -n 's/^GDAY_CODESIGN_IDENTITY=//p' "$env_file" | /usr/bin/tail -1)
        configured="${configured%\"}"; configured="${configured#\"}"
    fi
    if [ -n "$configured" ]; then printf '%s' "$configured"; return; fi
    local hash identities
    # The Team ID is the partition, so a silent switch between certificates could change teams
    # and bring the prompts back. The name's parenthesized code is a personal ID, so ask instead.
    identities=$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | /usr/bin/awk '/"Apple Development: / { print $2 }')
    if [ "$(printf '%s' "$identities" | /usr/bin/grep -c .)" -gt 1 ]; then
        echo "Several Apple Development certificates are valid." >&2
        echo "Set GDAY_CODESIGN_IDENTITY in apps/client-macos-swift/.env to the one to sign with." >&2
        return 1
    fi
    hash=$(printf '%s' "$identities" | /usr/bin/head -1)
    # A self-signed certificate is untrusted for policy checks but signs fine, so list without -v.
    [ -n "$hash" ] || hash=$(/usr/bin/security find-identity -p codesigning 2>/dev/null \
        | /usr/bin/awk '/"Gday Meetings Local"/ { print $2; exit }')
    printf '%s' "${hash:--}"
}
