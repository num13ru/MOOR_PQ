#!/bin/sh
# MOOR compose-network entrypoint.
# Usage: entrypoint.sh <da|relay|client> [nickname] [advertise-ip] [guard|middle|exit]
# Mounted read-only at /scripts by docker-compose.yml.
set -e

ENCLAVE=/enclave/local.enclave
DA_IP=172.28.0.10
DA_PORT=9030

wait_enclave() {
    until [ -f "$ENCLAVE" ]; do sleep 1; done
}

write_bind_rc() {
    # No CLI bind flag exists; config-file directive proven by configs/client.conf.
    printf 'BindAddress 0.0.0.0\n' > /tmp/extra.rc
}

case "$1" in
da)
    # Runs as root (see user: root in compose): keygen, publish enclave file, drop to moor.
    moor --keygen-enclave --advertise "$DA_IP" --data-dir /var/lib/moor/da > /tmp/kg.log 2>&1
    FP=$(grep -Eo '[0-9a-f]{64}' /tmp/kg.log | head -1)
    [ -n "$FP" ] || { echo "keygen: no fingerprint found" >&2; exit 1; }
    printf '%s:%s %s\n' "$DA_IP" "$DA_PORT" "$FP" > "$ENCLAVE"
    chown -R moor:moor /var/lib/moor/da
    write_bind_rc
    exec su -s /bin/sh moor -c "moor --mode da --DirPort $DA_PORT --advertise $DA_IP \
        --pow-difficulty 8 --data-dir /var/lib/moor/da --enclave $ENCLAVE \
        -f /tmp/extra.rc -v"
    ;;
relay)
    [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] || {
        echo "usage: entrypoint.sh relay <nickname> <advertise-ip> <guard|middle|exit>" >&2
        exit 1
    }
    case "$4" in
        guard) ROLE_FLAG=--guard ;;
        middle) ROLE_FLAG=--middle-only ;;
        exit) ROLE_FLAG=--exit ;;
        *) echo "unknown relay role: $4" >&2; exit 1 ;;
    esac
    wait_enclave
    write_bind_rc
    mkdir -p /var/lib/moor/relay
    exec moor --mode relay --ORPort 9001 --Nickname "$2" --advertise "$3" \
        "$ROLE_FLAG" --pow-difficulty 8 --data-dir /var/lib/moor/relay \
        --enclave "$ENCLAVE" -f /tmp/extra.rc -v
    ;;
client)
    wait_enclave
    sleep 8
    exec moor --enclave "$ENCLAVE" -f /usr/local/etc/moor/moorrc -v
    ;;
*)
    echo "usage: entrypoint.sh <da|relay|client> [nickname] [advertise-ip] [role]" >&2
    exit 1
    ;;
esac
