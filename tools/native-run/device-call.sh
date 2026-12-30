# SPDX-License-Identifier: MIT
# sourced by install-app.sh and restore-app.sh
# call FILE COMMAND: COMMAND on the device through $DEV, with FILE as its input.
# The touch 4's sshd refuses the right password now and then (1 login in 60);
# nothing has run on the device then, so those calls, and only those, are
# repeated. Any other failure is returned as it is.
call() {
    local i rc e
    e=$(mktemp)
    for i in 1 2 3 4 5; do
        rc=0; "$DEV" "$2" < "$1" 2> "$e" || rc=$?
        [ "$rc" != 0 ] && grep -q 'Permission denied (publickey' "$e" || break
        sleep 1
    done
    grep -v 'Permanently added\|^Permission denied, please try again' "$e" >&2 || true
    rm -f "$e"
    return "$rc"
}
