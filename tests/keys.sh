# shellcheck shell=bash
# SSH key login tests, sourced by tests/run.sh (uses check/t_ok/t_fail,
# section, LIB, drive, no_errors). Real tunnels through OpenSSH and Dropbear,
# logging in with the panel's keys.

KT_WWW=/root/kt-www
KT_PORT=8091

# kt_login PORT USER KEYFILE - the key logs in (ssh -N keeps running).
kt_login() {
    timeout 6 ssh -p "$1" -i "$3" -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
        -o PasswordAuthentication=no -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -N "$2@127.0.0.1" < /dev/null > /dev/null 2>&1
    [[ $? == 124 ]]
}
# kt_fetch PORT USER KEYFILE - download 1 MB through a key-authenticated tunnel.
kt_fetch() {
    local lp=$(( 20000 + RANDOM % 900 )) pid n
    timeout 60 ssh -p "$1" -i "$3" -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
        -o PasswordAuthentication=no -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -N -L "$lp:127.0.0.1:$KT_PORT" "$2@127.0.0.1" < /dev/null > /dev/null 2>&1 & pid=$!
    sleep 3
    n=$(curl -s -m 30 -o /dev/null -w '%{size_download}' "http://127.0.0.1:$lp/f1")
    kill "$pid" 2> /dev/null; wait "$pid" 2> /dev/null
    echo "downloaded: $n"; [[ $n == 1000000 ]]
}
kt_akeys() { echo "/home/$1/.ssh/authorized_keys"; }
export -f kt_login kt_fetch kt_akeys
export KT_PORT

key_tests() {
    local v=vpspanel web
    section "SSH key login (OpenSSH)"
    mkdir -p "$KT_WWW" && head -c 1000000 /dev/urandom > "$KT_WWW/f1"
    (cd "$KT_WWW" && exec python3 -m http.server "$KT_PORT" --bind 127.0.0.1 > /dev/null 2>&1) & web=$!
    $v delete t_key > /dev/null 2>&1; rm -f /root/kt-*.pem /root/kt-own /root/kt-own.pub
    ssh-keygen -q -t ed25519 -N '' -f /root/kt-own < /dev/null
    ssh-keygen -q -t ed25519 -N '' -f /root/kt-other < /dev/null
    check "account without a key"               bash -c "$v create t_key KeyPass123 5 0 > /dev/null && $v info t_key | grep -q '^SSH key: *none' && [[ ! -e /home/t_key ]]"
    check "key created (RSA, PEM)"              bash -c "$v key t_key > /root/kt-rsa.pem 2>/dev/null && chmod 600 /root/kt-rsa.pem && head -n1 /root/kt-rsa.pem | grep -q 'BEGIN RSA PRIVATE KEY' && cmp -s /root/kt-rsa.pem /root/vpspanel-keys/t_key.key"
    check "key files belong to root"            bash -c '[[ $(stat -c "%U %a" /root/vpspanel-keys/t_key.key) == "root 600" && $(stat -c "%U %a" /etc/vpspanel/keys/t_key.pub) == "root 600" && $(stat -c "%U %a" $(kt_akeys t_key)) == "root 644" && $(stat -c "%U %a" /home/t_key/.ssh) == "root 755" && $(stat -c "%U %a" /home/t_key) == "root 755" ]]'
    check "sshd allows keys for panel accounts" bash -c '[[ $(sshd -T -C user=t_key,host=localhost,addr=127.0.0.1 | awk "/^pubkeyauthentication/ {print \$2}") == yes ]]'
    check "key login opens a tunnel (OpenSSH)"  kt_fetch 22 t_key /root/kt-rsa.pem
    check "password still works"                bash -c "timeout 8 sshpass -p KeyPass123 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PreferredAuthentications=password -o PubkeyAuthentication=no -N t_key@127.0.0.1 < /dev/null > /dev/null 2>&1; [[ \$? == 124 ]]"
    check "another key is refused"              bash -c '! kt_login 22 t_key /root/kt-other'
    check "info shows the key"                  bash -c "$v info t_key | grep -qE '^SSH key: *RSA 3072 SHA256:.* \(active\)' && $v keys | grep -qE '^t_key +RSA +3072 +active +yes'"
    check "locked account: key refused"         bash -c "$v lock t_key > /dev/null && [[ ! -s \$(kt_akeys t_key) ]] && ! kt_login 22 t_key /root/kt-rsa.pem"
    check "unlocked: key works again"           bash -c "$v unlock t_key > /dev/null && kt_login 22 t_key /root/kt-rsa.pem"
    check "quota lock: key refused, reset: back" bash -c "$v quota t_key 0.001 > /dev/null; kt_fetch 22 t_key /root/kt-rsa.pem > /dev/null; kt_fetch 22 t_key /root/kt-rsa.pem > /dev/null; $v enforce; [[ \$($v info t_key | awk '/^Status:/ {print \$2}') == LOCKED && ! -s \$(kt_akeys t_key) ]] && ! kt_login 22 t_key /root/kt-rsa.pem && $v reset-traffic t_key > /dev/null && $v quota t_key 0 > /dev/null && kt_login 22 t_key /root/kt-rsa.pem"
    systemctl stop vpspanel-guard.timer
    while [[ $(systemctl show -p ActiveState --value vpspanel-guard.service) == activating ]]; do sleep 1; done
    check "expired: key refused"                bash -c "VPSP_NOW=\$(( \$(date +%s) + 6 * 86400 )) $v enforce && [[ ! -s \$(kt_akeys t_key) ]] && ! kt_login 22 t_key /root/kt-rsa.pem"
    check "renewed: key works again"            bash -c "$v renew t_key 5 > /dev/null && kt_login 22 t_key /root/kt-rsa.pem"
    systemctl start vpspanel-guard.timer
    check "Ed25519 key replaces the RSA key"    bash -c "$v key t_key ed25519 > /root/kt-ed.pem 2>/dev/null && chmod 600 /root/kt-ed.pem && head -n1 /root/kt-ed.pem | grep -q 'BEGIN OPENSSH PRIVATE KEY' && kt_login 22 t_key /root/kt-ed.pem && ! kt_login 22 t_key /root/kt-rsa.pem"
    check "user's own public key"               bash -c "$v key-set t_key \"\$(cat /root/kt-own.pub)\" > /dev/null && kt_login 22 t_key /root/kt-own && ! kt_login 22 t_key /root/kt-ed.pem && ! $v key-show t_key > /dev/null 2>&1 && [[ ! -e /root/vpspanel-keys/t_key.key ]]"
    check "invalid public keys are refused"     bash -c "! $v key-set t_key 'hello' 2>/dev/null && ! $v key-set t_key 'ssh-rsa AAAAinvalid' 2>/dev/null && ! $v key-set t_key 'command=\"x\" ssh-ed25519 AAAA' 2>/dev/null && ! $v key nobody_here 2>/dev/null && kt_login 22 t_key /root/kt-own"
    check "backup and restore keep the key"     bash -c "$v backup /root/kt-backup.tar.gz > /dev/null && tar -xzOf /root/kt-backup.tar.gz keys | grep -q '^t_key ssh-ed25519 ' && $v delete t_key > /dev/null && $v restore /root/kt-backup.tar.gz > /dev/null && kt_login 22 t_key /root/kt-own"

    section "SSH key login (Dropbear)"
    check "Dropbear installed (port 2151)"      bash -c "$LIB; dropbear_install 2151 > /dev/null && for i in \$(seq 40); do ss -ltn | grep -q ':2151 ' && exit 0; sleep 0.5; done; exit 1"
    check "key login opens a tunnel (Dropbear)" kt_fetch 2151 t_key /root/kt-own
    check "Dropbear: locked account refused"    bash -c "$v lock t_key > /dev/null && ! kt_login 2151 t_key /root/kt-own && $v unlock t_key > /dev/null && kt_login 2151 t_key /root/kt-own"
    check "Dropbear: RSA key from the panel"    bash -c "$v key t_key > /root/kt-rsa.pem 2>/dev/null && kt_login 2151 t_key /root/kt-rsa.pem && ! kt_login 2151 t_key /root/kt-own"
    check "Dropbear removed"                    bash -c "$LIB; dropbear_remove > /dev/null"

    section "SSH key login: removal and menus"
    check "key removed, password kept"          bash -c "$v key-del t_key > /dev/null && ! kt_login 22 t_key /root/kt-rsa.pem && [[ ! -e /etc/vpspanel/keys/t_key.pub && ! -e /root/vpspanel-keys/t_key.key && ! -e /home/t_key ]] && $v info t_key | grep -q '^SSH key: *none'"
    check "key screens open; key made from the menu" bash -c 'drive 1 15 1 t_key 1 k 5 k 0 0 x && no_errors && grep -q "SSH KEY LOGIN (OPTIONAL)" /tmp/vpsp-drive.out && grep -q "PRIVATE KEY OF t_key" /tmp/vpsp-drive.out && grep -q "BEGIN RSA PRIVATE KEY" /tmp/vpsp-drive.out && grep -qE "t_key +RSA 3072 +active" /tmp/vpsp-drive.out'
    check "deleting the account removes its key" bash -c "$v delete t_key > /dev/null && [[ ! -e /etc/vpspanel/keys/t_key.pub && ! -e /root/vpspanel-keys/t_key.key && ! -e /home/t_key ]]"
    check "same name again: old key does not work" bash -c "$v create t_key KeyPass123 5 0 > /dev/null && ! kt_login 22 t_key /root/kt-rsa.pem && $v delete t_key > /dev/null"
    check "guard clears keys of removed accounts" bash -c "$v create t_key2 KeyPass123 5 0 > /dev/null && $v key t_key2 > /dev/null 2>&1 && userdel -f t_key2 && sed -i '/^t_key2:/d' /etc/vpspanel/accounts.db && $v enforce && [[ ! -e /etc/vpspanel/keys/t_key2.pub && ! -e /root/vpspanel-keys/t_key2.key ]]; rm -rf /home/t_key2"
    kill "$web" 2> /dev/null; wait "$web" 2> /dev/null
    rm -rf "$KT_WWW" /root/kt-*.pem /root/kt-own /root/kt-own.pub /root/kt-other /root/kt-other.pub /root/kt-backup.tar.gz
}
