# shellcheck shell=bash
# vpspanel module: traffic control - data used by each account, data quotas
# and speed limits, for SSH/Dropbear accounts and V2Ray/Xray users.
#
# How SSH traffic is counted (all in the kernel, nothing is proxied):
#   OpenSSH   runs each tunnel as the account's own Linux user. Connections
#             those processes open are matched by owner (upload) and get a
#             connection mark carrying the UID; replies with that mark are
#             the download.
#   Dropbear  keeps its tunnels as root. bin/vpspanel-dropbear-log reads its
#             log, records which process serves which account (also used for
#             the online count and the login limiter) and marks the client's
#             own connection with the UID plus flag 0x8000: what the client
#             sends is upload, what goes back to it is download.
# Marks use bits 16-30 (mask 0x7fff0000) so software that uses the low bits
# keeps working. Rules live in chains VPSPANEL-TC-OUT and VPSPANEL-TC-IN; the
# guard reads their counters every minute and adds the difference to the
# database. Xray users are counted by Xray's statistics API (tc_xray_collect).
#
# Speed limits (KB/s, 1 KB = 1024 bytes) drop what goes over the rate
# (iptables hashlimit) in each direction. Xray users with a limit leave Xray through their own outbound,
# whose connections carry a mark the same rules match.
#
# Database ($TC_DIR/ssh.db and xray.db), one line per account:
#   name:quota_bytes:up:down:speed:flag:raw_up:raw_down:since:id
#     speed  KB/s; versions before 0.6.0 saved kbit/s (converted once,
#            _tc_speed_migrate)
#     flag   Q = the panel locked (SSH) or disabled (Xray) it for its quota
#     raw_*  kernel counter values at the last reading (SSH)
#     since  when the count was last started
#     id     mark number of an Xray user with a speed limit
#
# History ($TC_DIR/ssh.hist and xray.hist), for the usage report: one line
# "time name up down" per reading in which an account used data. Readings of
# the last 13 hours stay one per minute (exact 1-hour and 12-hour totals);
# older ones are summed into 15-minute blocks, which every time zone's
# midnight falls on, and kept 8 days (_tc_hist_compact).

TC_DIR="$VPSP_ETC/traffic"
TC_OUT=VPSPANEL-TC-OUT
TC_IN=VPSPANEL-TC-IN
TC_MASK=0x7fff0000       # mark bits that carry the account number
TC_MASKF=0x7fff8000      # ... plus the Dropbear flag
TC_FLAG=0x8000
TC_XID_MIN=30000         # mark numbers of Xray users: 30000-32767
VPSP_DB_RUN=${VPSP_DB_RUN:-/run/vpspanel/dropbear}

tc_file() { printf '%s/%s.db' "$TC_DIR" "$1"; }
tc_hist() { printf '%s/%s.hist' "$TC_DIR" "$1"; }

# Speeds saved in kbit/s (before 0.6.0) become KB/s, the rate the kernel was
# already given for them (so the rules stay the same).
_tc_speed_migrate() {
    local f tmp
    for f in "$(tc_file ssh)" "$(tc_file xray)"; do
        [[ -s $f ]] || continue
        tmp=$(mktemp "$f.XXXXXX") || return 1
        awk -F: -v OFS=: '$5 > 0 { $5 = int($5 * 125 / 1024); if ($5 < 1) $5 = 1 } 1' "$f" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"
    done
    : > "$TC_DIR/.speed-kbs"
}

# tc_locked CMD... - run CMD holding the traffic lock. The _tc_* functions
# expect the lock to be held; never take it twice in one call chain.
tc_locked() {
    local fd r
    mkdir -p "$TC_DIR" 2>/dev/null && chmod 700 "$TC_DIR" 2>/dev/null
    exec {fd}>>"$TC_DIR/.lock" || { "$@"; return; }
    if ! flock -w 60 "$fd"; then exec {fd}>&-; err "Traffic data is busy; try again."; return 1; fi
    [[ -f $TC_DIR/.speed-kbs ]] || _tc_speed_migrate
    "$@"; r=$?
    exec {fd}>&-
    return $r
}

# ------------------------------------------------------------- database ---
# tc_row KIND NAME - the stored line, or the defaults for a new account.
tc_row() {
    awk -F: -v u="$2" '$1 == u { print; f = 1; exit } END { exit !f }' "$(tc_file "$1")" 2>/dev/null \
        || printf '%s:0:0:0:0:-:0:0:%s:0\n' "$2" "$(now_epoch)"
}
# tc_get KIND NAME N
tc_get() { tc_row "$1" "$2" | cut -d: -f"$3"; }
tc_used() { tc_row "$1" "$2" | awk -F: '{ printf "%.0f\n", $3 + $4 }'; }

# _tc_put KIND LINE - insert or replace.
_tc_put() {
    local f tmp name=${2%%:*}
    f=$(tc_file "$1"); mkdir -p "$TC_DIR"; [[ -f $f ]] || : > "$f"
    tmp=$(mktemp "$f.XXXXXX") || return 1
    awk -F: -v u="$name" '$1 != u' "$f" > "$tmp"
    printf '%s\n' "$2" >> "$tmp"
    sort -t: -k1,1 -o "$tmp" "$tmp"
    chmod 600 "$tmp"; mv -f "$tmp" "$f"
}
_tc_del() {
    local f tmp
    f=$(tc_hist "$1")
    if [[ -f $f ]] && tmp=$(mktemp "$f.XXXXXX"); then
        awk -v u="$2" '$2 != u' "$f" > "$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$f"
    fi
    f=$(tc_file "$1")
    [[ -f $f ]] || return 0
    tmp=$(mktemp "$f.XXXXXX") || return 1
    awk -F: -v u="$2" '$1 != u' "$f" > "$tmp"
    chmod 600 "$tmp"; mv -f "$tmp" "$f"
}
# _tc_set KIND NAME N VALUE [N VALUE...] - change fields of one line.
_tc_set() {
    local kind=$1 name=$2 row; shift 2
    row=$(tc_row "$kind" "$name")
    while (( $# >= 2 )); do
        row=$(awk -F: -v OFS=: -v n="$1" -v v="$2" '{ $n = v; print }' <<< "$row")
        shift 2
    done
    _tc_put "$kind" "$row"
}

tc_over() { awk -F: '$2 > 0 && $3 + $4 >= $2 { f = 1 } END { exit !f }' <<< "$(tc_row "$1" "$2")"; }
tc_flagged() { [[ $(tc_get "$1" "$2" 6) == Q ]]; }
# Names the panel disabled for their quota (Xray rebuild).
tc_blocked_names() { [[ ${TRAFFIC_ON:-1} == 1 ]] || return 0; awk -F: '$6 == "Q" { print $1 }' "$(tc_file "$1")" 2>/dev/null; }

# Defaults for an account that was just created (fresh count).
tc_new_account() {
    local kind=$1 name=$2 q=0 s=0
    q=$(gb_to_bytes "${DEFAULT_QUOTA_GB:-0}") || q=0
    s=$(default_speed)
    tc_locked _tc_new "$kind" "$name" "$q" "$s"
}
_tc_new() {
    local id=0
    [[ $1 == xray ]] && (( $4 > 0 )) && { id=$(_tc_free_xid) || id=0; }
    _tc_put "$1" "$2:$3:0:0:$4:-:0:0:$(now_epoch):$id"
}
tc_forget() { tc_locked _tc_del "$@"; }

# tc_restore_limits USER FILE - quota and speed of USER from a backup's
# "name:quota_bytes:speed:K" list (no ":K": a backup from before 0.6.0, speed
# in kbit/s); the count starts from zero.
tc_restore_limits() {
    local q s unit
    IFS=: read -r _ q s unit < <(awk -F: -v u="$1" '$1 == u { print; exit }' "$2" 2>/dev/null) || return 0
    [[ $q =~ ^[0-9]+$ && $s =~ ^[0-9]+$ ]] || return 0
    [[ $unit == K ]] || s=$(kbit_to_kbs "$s")
    tc_locked _tc_put ssh "$1:$q:0:0:$s:-:0:0:$(now_epoch):0"
}

# Smallest free mark number for an Xray user (not a panel UID either).
_tc_free_xid() {
    local used id
    used=" $(awk -F: '$10 > 0 { printf "%s ", $10 }' "$(tc_file xray)" 2>/dev/null) $(getent passwd | awk -F: -v m="$TC_XID_MIN" '$3 >= m && $3 < 32768 { printf "%s ", $3 }') "
    for (( id = TC_XID_MIN; id < 32768; id++ )); do
        [[ $used == *" $id "* ]] || { echo "$id"; return 0; }
    done
    return 1
}

# ------------------------------------------------------- SSH: iptables ---
tc_families() {
    has_cmd iptables && iptables -w -L INPUT -n > /dev/null 2>&1 && echo iptables
    has_cmd ip6tables && ip6tables -w -L INPUT -n > /dev/null 2>&1 && echo ip6tables
    return 0
}

# Jumps into the panel chains, in the order they must head INPUT/OUTPUT.
tc_jumps() {
    printf '%s\n' "OUTPUT -m owner --gid-owner $VPSP_GROUP -j $TC_OUT" \
                  "OUTPUT -m connmark --mark $TC_FLAG/$TC_FLAG -j $TC_OUT" \
                  "OUTPUT -m mark ! --mark 0x0/$TC_MASK -j $TC_OUT" \
                  "INPUT -m connmark ! --mark 0x0/$TC_MASK -j $TC_IN"
}

# The wanted rules, in iptables-restore form (same for both families).
tc_rules() {
    local db_ssh db_xray
    db_ssh=$(tc_file ssh); db_xray=$(tc_file xray)
    printf '*filter\n:%s - [0:0]\n:%s - [0:0]\n' "$TC_OUT" "$TC_IN"
    {
        db_users | sed 's/^/A /'
        getent passwd | awk -F: '{ print "P", $1, $3 }'
        [[ -f $db_ssh ]] && awk -F: '{ print "S", $1, $5 }' "$db_ssh"
        # Xray users with a speed limit (and a mark number).
        [[ -f $db_xray ]] && declare -F xray_installed > /dev/null && xray_installed && awk -F: '$5 > 0 && $10 > 0 && $6 != "Q" { print "X", $1, $5, $10 }' "$db_xray"
    } | awk -v out="$TC_OUT" -v in_="$TC_IN" -v mask="$TC_MASK" -v maskf="$TC_MASKF" '
        # hl KB DIR ID - drop what goes over KB/s. No --hashlimit-burst: in
        # byte mode it counts extra whole seconds at full speed, so each user
        # starts with one second of the rate, the least the kernel allows,
        # and speed tests read the limit. The rate is part of the name: the
        # kernel keeps the first settings of a table while its name is in use,
        # so a changed limit needs a new name (at most 15 characters).
        function hl(kb, dir, id,   r) { r = int(kb); if (r < 1) r = 1
            return sprintf("-m hashlimit --hashlimit-above %dkb/s --hashlimit-name vp%s%x_%x", r, dir, id, r) }
        $1 == "A" { acct[++n] = $2; next }
        $1 == "P" { uid[$2] = $3; next }
        $1 == "S" { spd[$2] = $3; next }
        $1 == "X" { xn[++nx] = $2; xs[nx] = $3; xi[nx] = $4; next }
        END {
            for (i = 1; i <= n; i++) {
                u = acct[i]; if (!(u in uid)) continue
                id = uid[u] + 0; if (id <= 0 || id >= 32768) continue
                m = sprintf("0x%x", id * 65536); mf = sprintf("0x%x", id * 65536 + 32768); kb = spd[u] + 0
                # OpenSSH: connections opened by the account (upload), replies (download).
                if (kb > 0) printf "-A %s -m owner --uid-owner %d %s -j DROP\n", out, id, hl(kb, "u", id)
                printf "-A %s -m owner --uid-owner %d -m comment --comment \"vpsp/up/%s\" -j CONNMARK --set-xmark %s/%s\n", out, id, u, m, maskf
                if (kb > 0) printf "-A %s -m connmark --mark %s/%s -m conntrack --ctdir REPLY %s -j DROP\n", in_, m, maskf, hl(kb, "d", id)
                printf "-A %s -m connmark --mark %s/%s -m conntrack --ctdir REPLY -m comment --comment \"vpsp/dn/%s\" -j RETURN\n", in_, m, maskf, u
                # Dropbear: the client connection (sent by the client = upload).
                if (kb > 0) printf "-A %s -m connmark --mark %s/%s -m conntrack --ctdir ORIGINAL %s -j DROP\n", in_, mf, maskf, hl(kb, "U", id)
                printf "-A %s -m connmark --mark %s/%s -m conntrack --ctdir ORIGINAL -m comment --comment \"vpsp/up/%s\" -j RETURN\n", in_, mf, maskf, u
                if (kb > 0) printf "-A %s -m connmark --mark %s/%s -m conntrack --ctdir REPLY %s -j DROP\n", out, mf, maskf, hl(kb, "D", id)
                printf "-A %s -m connmark --mark %s/%s -m conntrack --ctdir REPLY -m comment --comment \"vpsp/dn/%s\" -j RETURN\n", out, mf, maskf, u
            }
            # Xray users with a speed limit: Xray marks their connections.
            for (i = 1; i <= nx; i++) {
                m = sprintf("0x%x", xi[i] * 65536)
                printf "-A %s -m mark --mark %s/%s %s -j DROP\n", out, m, mask, hl(xs[i], "xu", xi[i])
                printf "-A %s -m mark --mark %s/%s -j CONNMARK --save-mark --nfmask %s --ctmask %s\n", out, m, mask, mask, mask
                printf "-A %s -m connmark --mark %s/%s -m conntrack --ctdir REPLY %s -j DROP\n", in_, m, maskf, hl(xs[i], "xd", xi[i])
            }
        }'
    echo COMMIT
}

# "name up down" totals of the counting rules, both families.
tc_ssh_counters() {
    local t
    for t in $(tc_families); do "$t-save" -c -t filter 2>/dev/null; done | awk '
        /^\[[0-9]+:[0-9]+\] -A VPSPANEL-TC-(OUT|IN) .*vpsp\/(up|dn)\// {
            split(substr($1, 2, length($1) - 2), c, ":")
            match($0, /vpsp\/(up|dn)\/[a-z0-9_-]+/); s = substr($0, RSTART + 5, RLENGTH - 5)
            n = substr(s, 4); if (substr(s, 1, 2) == "up") up[n] += c[2]; else dn[n] += c[2]; seen[n] = 1 }
        END { for (n in seen) printf "%s %.0f %.0f\n", n, up[n], dn[n] }'
}

# _tc_ssh_merge - add what the counters grew by since the last reading to
# ssh.db; adds lines for new accounts and drops lines of deleted ones.
_tc_ssh_merge() {
    local f tmp cnt now
    f=$(tc_file ssh); mkdir -p "$TC_DIR"; [[ -f $f ]] || : > "$f"
    now=$(now_epoch)
    cnt=$(tc_ssh_counters)
    tmp=$(mktemp "$f.XXXXXX") || return 1
    _tc_hist_touch ssh
    { printf '%s\n' "$cnt" | sed '/^$/d; s/^/C /'; db_users | sed 's/^/A /'; sed 's/^/D /' "$f"; } | awk -v now="$now" -v hist="$(tc_hist ssh)" '
        $1 == "C" { cu[$2] = $3; cd[$2] = $4; next }
        $1 == "A" { acct[$2] = 1; next }
        { sub(/^D /, ""); split($0, r, ":"); if (!(r[1] in acct)) next
          for (i = 1; i <= 10; i++) if (r[i] == "") r[i] = (i == 6 ? "-" : (i == 9 ? now : 0))
          row[r[1]] = 1
          u = cu[r[1]] + 0; d = cd[r[1]] + 0
          du = (u >= r[7] ? u - r[7] : u); dd = (d >= r[8] ? d - r[8] : d)
          r[3] += du; r[4] += dd
          if (du + dd > 0) printf "%s %s %.0f %.0f\n", now, r[1], du, dd >> hist
          printf "%s:%.0f:%.0f:%.0f:%s:%s:%.0f:%.0f:%s:%s\n", r[1], r[2], r[3], r[4], r[5], r[6], u, d, r[9], r[10] }
        END { for (a in acct) if (!(a in row)) {
                  printf "%s:0:%.0f:%.0f:0:-:%.0f:%.0f:%s:0\n", a, cu[a], cd[a], cu[a], cd[a], now
                  if (cu[a] + cd[a] > 0) printf "%s %s %.0f %.0f\n", now, a, cu[a], cd[a] >> hist }
              close(hist) }' \
        | sort -t: -k1,1 > "$tmp"
    chmod 600 "$tmp"; mv -f "$tmp" "$f"
}

# _tc_ssh_zero_raw - the kernel counters start from zero again.
_tc_ssh_zero_raw() {
    local f tmp; f=$(tc_file ssh); [[ -f $f ]] || return 0
    tmp=$(mktemp "$f.XXXXXX") || return 1
    awk -F: -v OFS=: '{ $7 = 0; $8 = 0; print }' "$f" > "$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$f"
}

# Put the panel jumps first in INPUT/OUTPUT, so firewalls that accept
# established traffic early (UFW) cannot hide it from the counters.
_tc_jumps_ensure() {
    local t=$1 chain rest n ok
    for chain in OUTPUT INPUT; do
        n=$(tc_jumps | grep -c "^$chain ")
        ok=1
        [[ $($t -w -S "$chain" 2>/dev/null | grep -c -- "-j VPSPANEL-TC-") == "$n" ]] || ok=0
        (( ok )) && $t -w -S "$chain" 2>/dev/null | sed -n "2,$((n + 1))p" | grep -qv -- "-j VPSPANEL-TC-" && ok=0
        (( ok )) && continue
        while read -r _ rest; do
            # shellcheck disable=SC2086
            while $t -w -C "$chain" $rest 2>/dev/null; do $t -w -D "$chain" $rest; done
        done < <(tc_jumps | grep "^$chain ")
        n=0
        while read -r _ rest; do
            n=$((n + 1))
            # shellcheck disable=SC2086
            $t -w -I "$chain" "$n" $rest || warn "$t: could not add the traffic rule to $chain."
        done < <(tc_jumps | grep "^$chain ")
    done
}

# _tc_apply [force] - install the rules when they differ from what is in the
# kernel (also after a reboot). The counters are read first, so nothing is lost.
_tc_apply() {
    local want t rebuild=${1:-} fams
    fams=$(tc_families)
    [[ -n $fams ]] || return 0
    want=$(tc_rules)
    for t in $fams; do
        [[ $want == "$(cat "$TC_DIR/.applied-$t" 2>/dev/null)" ]] || rebuild=1
        $t -w -S "$TC_OUT" > /dev/null 2>&1 && $t -w -S "$TC_IN" > /dev/null 2>&1 || rebuild=1
        [[ $($t -w -S "$TC_OUT" 2>/dev/null | grep -c '^-A') == "$(grep -c "^-A $TC_OUT " <<< "$want")" ]] || rebuild=1
        [[ $($t -w -S "$TC_IN" 2>/dev/null | grep -c '^-A') == "$(grep -c "^-A $TC_IN " <<< "$want")" ]] || rebuild=1
    done
    if [[ -n $rebuild ]]; then
        _tc_ssh_merge
        local failed=0
        for t in $fams; do
            if printf '%s\n' "$want" | "$t-restore" -w --noflush; then
                (umask 077; printf '%s\n' "$want" > "$TC_DIR/.applied-$t")
            else
                failed=1; rm -f "$TC_DIR/.applied-$t"; warn "$t: the traffic rules could not be installed."
            fi
        done
        # New rules count from zero. A refused set keeps the old rules and
        # their counters, which must not be counted a second time.
        (( failed )) || _tc_ssh_zero_raw
    fi
    for t in $fams; do _tc_jumps_ensure "$t"; done
    return 0
}

# Remove every panel traffic rule (counting switched off, or uninstall).
_tc_remove() {
    local t chain rest
    _tc_ssh_merge
    for t in iptables ip6tables; do
        has_cmd "$t" || continue
        while read -r chain rest; do
            # shellcheck disable=SC2086
            while $t -w -C "$chain" $rest 2>/dev/null; do $t -w -D "$chain" $rest; done
        done < <(tc_jumps)
        for chain in "$TC_OUT" "$TC_IN"; do $t -w -F "$chain" 2>/dev/null; $t -w -X "$chain" 2>/dev/null; done
        rm -f "$TC_DIR/.applied-$t"
    done
    _tc_ssh_zero_raw
    return 0
}

# Lock SSH accounts that used up their quota (and close their sessions);
# unlock the ones the panel locked once they are under it again.
_tc_ssh_quota() {
    local u over flag
    while IFS=: read -r u over flag; do
        acct_os_exists "$u" || continue
        if (( over )); then
            if ! acct_is_locked "$u"; then
                usermod -L "$u" && _hook key_sync "$u" && acct_kill_sessions "$u"
                [[ $flag == Q ]] || log_event "traffic: $u locked, data quota used ($(fmt_bytes "$(tc_used ssh "$u")"))"
                _tc_set ssh "$u" 6 Q
            fi
        elif [[ $flag == Q ]]; then
            acct_is_locked "$u" && usermod -U "$u"
            _hook key_sync "$u"
            _tc_set ssh "$u" 6 -
            log_event "traffic: $u unlocked (under its data quota)"
        fi
    done < <(awk -F: '{ over = ($2 > 0 && $3 + $4 >= $2); if (over || $6 == "Q") print $1 ":" over ":" $6 }' "$(tc_file ssh)" 2>/dev/null)
}

# Every minute (guard): counters -> database, rules, quotas.
_tc_enforce() {
    if [[ ${TRAFFIC_ON:-1} != 1 ]]; then
        if [[ -n $(tc_families) ]] && iptables -w -S "$TC_OUT" > /dev/null 2>&1; then _tc_remove; fi
        # Without counting there are no quotas: let quota-locked accounts in.
        local u
        for u in $(awk -F: '$6 == "Q" { print $1 }' "$(tc_file ssh)" 2>/dev/null); do
            acct_os_exists "$u" && acct_is_locked "$u" && usermod -U "$u"
            _hook key_sync "$u"
            _tc_set ssh "$u" 6 -
            log_event "traffic: $u unlocked (counting switched off)"
        done
        return 0
    fi
    if [[ -z $(find "$TC_DIR/.hist-compacted" -mmin -60 2>/dev/null) ]]; then
        _tc_hist_compact ssh; _tc_hist_compact xray; : > "$TC_DIR/.hist-compacted"
    fi
    [[ -n $(tc_families) ]] || return 0
    _tc_ssh_merge
    _tc_apply
    _tc_ssh_quota
    return 0
}
tc_enforce() { tc_locked _tc_enforce; }
tc_apply()   { [[ ${TRAFFIC_ON:-1} == 1 ]] || return 0; tc_locked _tc_apply; }

# ------------------------------------------------------- Dropbear sessions ---
# Dropbear processes serving USER (recorded by vpspanel-dropbear-log).
tc_dropbear_pids() {
    local f pid c
    [[ -d $VPSP_DB_RUN ]] || return 0
    for f in $(grep -lx -- "$1" "$VPSP_DB_RUN"/* 2>/dev/null); do
        pid=${f##*/}
        [[ $pid =~ ^[0-9]+$ ]] || continue
        c=''; { read -r c < "/proc/$pid/comm"; } 2>/dev/null
        if [[ $c == dropbear ]]; then echo "$pid"; else rm -f "$f"; fi
    done
}

# -------------------------------------------------------------- Xray side ---
XR_API_ADDR=127.0.0.1:62790

# tc_xray_collect - add Xray's per-user counters to xray.db and reset them.
# Called with the Xray lock held, before every Xray restart and every minute.
tc_xray_collect() {
    [[ ${TRAFFIC_ON:-1} == 1 ]] || return 0
    declare -F xray_installed > /dev/null && xray_installed || return 0
    systemctl is-active --quiet vpspanel-xray 2>/dev/null || return 0
    jq -e '.api.listen' "$XRAY_CONF" > /dev/null 2>&1 || return 0
    local out cnt
    out=$(timeout 10 "$XRAY_BIN" api statsquery --server="$XR_API_ADDR" -pattern 'user>>>' -reset 2>/dev/null) || return 0
    cnt=$(jq -r '.stat[]? | select(.name | test("^user>>>.+>>>traffic>>>(up|down)link$")) | (.name | split(">>>")) as $p
                 | "\($p[1]) \($p[3]) \(.value // 0)"' <<< "$out" 2>/dev/null \
          | awk '{ if ($2 == "uplink") up[$1] += $3; else dn[$1] += $3; s[$1] = 1 }
                 END { for (n in s) printf "%s %.0f %.0f\n", n, up[n], dn[n] }')
    [[ -n $cnt ]] || return 0
    tc_locked _tc_xray_add "$cnt"
}
_tc_xray_add() {
    local f tmp now; f=$(tc_file xray); now=$(now_epoch)
    mkdir -p "$TC_DIR"; [[ -f $f ]] || : > "$f"
    tmp=$(mktemp "$f.XXXXXX") || return 1
    _tc_hist_touch xray
    { printf '%s\n' "$1" | sed '/^$/d; s/^/C /'; cut -d: -f1 "$XRAY_USERS" 2>/dev/null | sed '/^$/d; s/^/A /'; sed 's/^/D /' "$f"; } | awk -v now="$now" -v hist="$(tc_hist xray)" '
        $1 == "C" { cu[$2] = $3; cd[$2] = $4; next }
        $1 == "A" { acct[$2] = 1; next }
        { sub(/^D /, ""); split($0, r, ":"); if (!(r[1] in acct)) next
          for (i = 1; i <= 10; i++) if (r[i] == "") r[i] = (i == 6 ? "-" : (i == 9 ? now : 0))
          row[r[1]] = 1
          if (cu[r[1]] + cd[r[1]] > 0) printf "%s %s %.0f %.0f\n", now, r[1], cu[r[1]], cd[r[1]] >> hist
          printf "%s:%.0f:%.0f:%.0f:%s:%s:0:0:%s:%s\n", r[1], r[2], r[3] + cu[r[1]], r[4] + cd[r[1]], r[5], r[6], r[9], r[10] }
        END { for (a in acct) if (!(a in row)) {
                  printf "%s:0:%.0f:%.0f:0:-:0:0:%s:0\n", a, cu[a], cd[a], now
                  if (cu[a] + cd[a] > 0) printf "%s %s %.0f %.0f\n", now, a, cu[a], cd[a] >> hist }
              close(hist) }' \
        | sort -t: -k1,1 > "$tmp"
    chmod 600 "$tmp"; mv -f "$tmp" "$f"
}

# _tc_xray_quota - flag Xray users over their quota (the rebuild leaves them
# out of every inbound) and clear the flag when they are under it again.
_tc_xray_quota() {
    local u over flag
    while IFS=: read -r u over flag; do
        if (( over )) && [[ $flag != Q ]]; then
            _tc_set xray "$u" 6 Q; log_event "traffic: xray user $u disabled, data quota used"
        elif (( ! over )) && [[ $flag == Q ]]; then
            _tc_set xray "$u" 6 -; log_event "traffic: xray user $u enabled again"
        fi
    done < <(awk -F: '{ over = ($2 > 0 && $3 + $4 >= $2); if (over || $6 == "Q") print $1 ":" over ":" $6 }' "$(tc_file xray)" 2>/dev/null)
}

# tc_xray_config JSON - add the statistics API and per-user speed-limit
# outbounds to an Xray configuration (used by xray_rebuild).
tc_xray_config() {
    local lim='[]' on=false
    if [[ ${TRAFFIC_ON:-1} == 1 ]]; then
        on=true
        lim=$(awk -F: '$5 > 0 && $10 > 0 && $6 != "Q" { printf "%s %.0f\n", $1, $10 * 65536 }' "$(tc_file xray)" 2>/dev/null \
              | jq -Rn '[inputs | split(" ") | {name: .[0], mark: (.[1] | tonumber)}]')
    fi
    jq --argjson on "$on" --arg listen "$XR_API_ADDR" --argjson lim "$lim" '
        (if $on then
            .stats = (.stats // {})
            | .api = {tag: "api", listen: $listen, services: ["StatsService"]}
            | .policy.levels["0"] = ((.policy.levels["0"] // {}) + {statsUserUplink: true, statsUserDownlink: true})
         else del(.api) end)
        | ([.outbounds[]? | select(.tag == "direct")][0] // {protocol: "freedom"}) as $d
        | .outbounds = ([.outbounds[]? | select((.tag // "") | startswith("vpsp-lim-") | not)]
                        + [$lim[] as $l | $d + {tag: ("vpsp-lim-" + $l.name), streamSettings: (($d.streamSettings // {}) | .sockopt.mark = $l.mark)}])
        | .routing.rules = ([(.routing.rules // [])[] | select((.ruleTag // "") | startswith("vpsp-lim-") | not)]
                        + [$lim[] | {type: "field", ruleTag: ("vpsp-lim-" + .name), user: [.name], outboundTag: ("vpsp-lim-" + .name)}])' <<< "$1"
}

# ---------------------------------------------------------------- actions ---
# tc_known KIND NAME - NAME is an account of that kind.
tc_known() {
    case $1 in
        ssh)  acct_is_panel "$2" || { err "No account '$2'."; return 1; } ;;
        xray) declare -F xray_user_get > /dev/null && xray_user_get "$2" > /dev/null || { err "No Xray user '$2'."; return 1; } ;;
        *)    return 1 ;;
    esac
}

# After a change: SSH rules and locks at once, Xray configuration rebuilt.
_tc_after() {
    if [[ $1 == ssh ]]; then
        [[ ${TRAFFIC_ON:-1} == 1 ]] && tc_locked _tc_apply
        tc_locked _tc_ssh_quota
    else
        tc_locked _tc_xray_quota
        declare -F xray_apply_users > /dev/null && xray_installed && xr_locked xray_apply_users > /dev/null
        [[ ${TRAFFIC_ON:-1} == 1 ]] && tc_locked _tc_apply
    fi
    return 0
}

# tc_set_quota KIND NAME GB
tc_set_quota() {
    local b
    tc_known "$1" "$2" || return 1
    b=$(gb_to_bytes "$3") || { err "Enter the quota in GB, e.g. 50 or 0.5 (0 = unlimited)."; return 1; }
    tc_locked _tc_set "$1" "$2" 2 "$b" || return 1
    log_event "traffic: $1 $2 quota $( (( b )) && fmt_bytes "$b" || echo unlimited)"
    _tc_after "$1"
}

# tc_set_speed KIND NAME KBS - KB/s, each direction (0 = unlimited).
tc_set_speed() {
    local k
    tc_known "$1" "$2" || return 1
    k=$(speed_value "$3") || { err "Enter the speed in KB/s: 0 (unlimited) or $SPEED_MIN-$SPEED_MAX, e.g. 512."; return 1; }
    tc_locked _tc_set_speed "$1" "$2" "$k" || return 1
    log_event "traffic: $1 $2 speed $(fmt_speed "$k")"
    _tc_after "$1"
}
_tc_set_speed() {
    local id
    id=$(tc_get "$1" "$2" 10)
    if [[ $1 == xray && $3 -gt 0 && ${id:-0} -eq 0 ]]; then
        id=$(_tc_free_xid) || { err "No free mark number for another Xray speed limit."; return 1; }
    fi
    _tc_set "$1" "$2" 5 "$3" 10 "${id:-0}"
}

# tc_reset KIND NAME|--all - start the count again (unlocks quota locks).
tc_reset() {
    local n
    if [[ $2 == --all ]]; then
        tc_locked _tc_reset_all "$1" || return 1
        log_event "traffic: $1 all counts reset"
    else
        tc_known "$1" "$2" || return 1
        tc_locked _tc_set "$1" "$2" 3 0 4 0 9 "$(now_epoch)" || return 1
        log_event "traffic: $1 $2 count reset"
    fi
    _tc_after "$1"
    n=$2; [[ $n == --all ]] && n="every user"
    ok "Data count of $n starts again from zero."
}
_tc_reset_all() {
    local f tmp; f=$(tc_file "$1"); [[ -f $f ]] || return 0
    tmp=$(mktemp "$f.XXXXXX") || return 1
    awk -F: -v OFS=: -v now="$(now_epoch)" '{ $3 = 0; $4 = 0; $9 = now; print }' "$f" > "$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$f"
}

# Renewal: a new period starts a new count when RESET_ON_RENEW is on.
# For Xray, call it before the configuration is rebuilt.
tc_on_renew() {
    [[ ${RESET_ON_RENEW:-1} == 1 ]] || return 0
    tc_locked _tc_set "$1" "$2" 3 0 4 0 9 "$(now_epoch)" || return 0
    if [[ $1 == ssh ]]; then tc_locked _tc_ssh_quota; else tc_locked _tc_xray_quota; fi
    return 0
}

# "name used quota speed flag since" for every account of KIND.
tc_report() {
    local kind=$1 names
    if [[ $kind == ssh ]]; then names=$(db_users); else names=$(cut -d: -f1 "$XRAY_USERS" 2>/dev/null); fi
    { printf '%s\n' "$names" | sed '/^$/d; s/^/A /'; sed 's/^/D /' "$(tc_file "$kind")" 2>/dev/null; } | awk -v now="$(now_epoch)" '
        $1 == "A" { o[++n] = $2; next }
        { sub(/^D /, ""); split($0, r, ":"); u[r[1]] = r[3] + r[4]; q[r[1]] = r[2]; s[r[1]] = r[5]; f[r[1]] = r[6]; t[r[1]] = r[9] }
        END { for (i = 1; i <= n; i++) { a = o[i]; printf "%s %.0f %.0f %d %s %s\n", a, u[a], q[a], s[a], (f[a] == "" ? "-" : f[a]), (t[a] == "" ? now : t[a]) } }'
}

# Text for one account: "1.20 GB of 50.00 GB" / "1.20 GB (no quota)".
tc_usage_text() {
    local used quota
    read -r used quota < <(tc_row "$1" "$2" | awk -F: '{ printf "%.0f %.0f\n", $3 + $4, $2 }')
    if (( quota > 0 )); then printf '%s of %s' "$(fmt_bytes "$used")" "$(fmt_bytes "$quota")"
    else printf '%s (no quota)' "$(fmt_bytes "$used")"; fi
}

# --------------------------------------------------------- usage history ---
_tc_hist_touch() { local h; h=$(tc_hist "$1"); [[ -f $h ]] || (umask 077; : > "$h"); }

# _tc_hist_compact KIND - readings older than 13 hours into 15-minute
# blocks; nothing older than 8 days is kept.
_tc_hist_compact() {
    local f tmp; f=$(tc_hist "$1")
    [[ -s $f ]] || return 0
    tmp=$(mktemp "$f.XXXXXX") || return 1
    awk -v now="$(now_epoch)" '
        $1 < now - 8 * 86400 { next }
        $1 < now - 13 * 3600 { k = ($1 - $1 % 900) " " $2; u[k] += $3; d[k] += $4; next }
        { print }
        END { for (k in u) printf "%s %.0f %.0f\n", k, u[k], d[k] }' "$f" > "$tmp"
    chmod 600 "$tmp"; mv -f "$tmp" "$f"
}

# tc_day_start N - when the day N days ago began, on the server clock (UTC
# with LOCAL_TIME=0). Counted from noon, so summer time cannot skip a day.
tc_day_start() {
    local -a tz=()
    [[ ${LOCAL_TIME:-1} == 1 ]] || tz=(env TZ=UTC)
    local noon
    noon=$("${tz[@]}" date -d "$("${tz[@]}" date -d "@$(now_epoch)" +%F) 12:00" +%s) || return 1
    "${tz[@]}" date -d "$("${tz[@]}" date -d "@$(( noon - $1 * 86400 ))" +%F)" +%s
}

# tc_windows KIND - "name last_hour last_12_hours today yesterday last_7_days"
# (bytes, upload + download) for every account, then "#since TIME" (the
# oldest reading kept, empty if none).
tc_windows() {
    local kind=$1 names now t0 y0
    now=$(now_epoch)
    t0=$(tc_day_start 0) || t0=$(( now - now % 86400 ))
    y0=$(tc_day_start 1) || y0=$(( t0 - 86400 ))
    if [[ $kind == ssh ]]; then names=$(db_users); else names=$(cut -d: -f1 "$XRAY_USERS" 2>/dev/null); fi
    { printf '%s\n' "$names" | sed '/^$/d; s/^/A /'; sed 's/^/H /' "$(tc_hist "$kind")" 2>/dev/null; } \
        | awk -v now="$now" -v t0="$t0" -v y0="$y0" '
        $1 == "A" { o[++n] = $2; next }
        { t = $2; a = $3; b = $4 + $5
          if (first == "" || t < first) first = t
          if (t > now - 3600) h1[a] += b
          if (t > now - 43200) h12[a] += b
          if (t >= t0) td[a] += b; else if (t >= y0) yd[a] += b
          if (t > now - 604800) wk[a] += b }
        END { for (i = 1; i <= n; i++) { a = o[i]; printf "%s %.0f %.0f %.0f %.0f %.0f\n", a, h1[a], h12[a], td[a], yd[a], wk[a] }
              printf "#since %s\n", first }'
}

# tc_report_table KIND - the usage report (menu and CLI); fails if there
# are no accounts.
tc_report_table() {
    local since out
    out=$(tc_windows "$1" | awk -v Y="$C_YLW" -v W="$C_WHT" -v R="$C_RST" -v sep="$(ui_sep)" '
        function f(b,   i, fmt) { if (b <= 0) return "-"
            i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ }
            if (i == 1) return sprintf("%dB", b)
            fmt = "%.0f%s"; if (b < 100) fmt = "%.1f%s"; if (b < 10) fmt = "%.2f%s"
            return sprintf(fmt, b, substr("BKMGT", i, 1)) }
        BEGIN { printf " %s%-4s %-12s %7s %7s %7s %9s %7s%s\n%s\n", Y, "No.", "USER", "1HR", "12HR", "TODAY", "YESTERDAY", "WEEKLY", R, sep }
        $1 == "#since" { print "#since " $2; next }
        { n++; for (i = 2; i <= 6; i++) t[i] += $i
          printf " %3d) %s%-12s%s %7s %7s %7s %9s %7s\n", n, W, substr($1, 1, 12), R, f($2), f($3), f($4), f($5), f($6) }
        END { if (!n) exit 1
              printf "%s\n %s%-17s%s %7s %7s %7s %9s %7s\n", sep, W, "TOTAL", R, f(t[2]), f(t[3]), f(t[4]), f(t[5]), f(t[6]) }') \
        || { ui_center "THERE ARE NO USERS YET" "$C_YLW"; return 1; }
    since=$(sed -n 's/^#since //p' <<< "$out")
    grep -v '^#since' <<< "$out"
    printf ' %s\n' "${C_DIM}Upload + download; K/M/G = KB/MB/GB. WEEKLY = the last 7 days."
    if [[ -z $since ]]; then
        printf ' %s\n' "Nothing recorded yet: the guard records every minute.${C_RST}"
    elif (( since > $(now_epoch) - 604800 )); then
        printf ' %s\n' "Recorded since $(fmt_date "$since").${C_RST}"
    else
        printf ' %s\n' "Days follow the $( [[ ${LOCAL_TIME:-1} == 1 ]] && echo "server clock" || echo "UTC clock").${C_RST}"
    fi
    [[ ${TRAFFIC_ON:-1} == 1 ]] || warn "Traffic counting is off: nothing new is recorded."
    return 0
}

# ------------------------------------------------------------------- menu ---
m_tc_report() {
    clear 2>/dev/null; ui_title "DATA USAGE REPORT ($(tc_kind_name "$1"))"
    tc_report_table "$1"
}

tc_table() {   # tc_table KIND
    local kind=$1 n=0 name used quota speed flag since st pct
    printf ' %s%-4s %-18s %10s %10s %5s %9s %s%s\n' "$C_YLW" "No." "User" "Used" "Quota" "Use%" "KB/s" "" "$C_RST"
    ui_sep
    while read -r name used quota speed flag since; do
        n=$((n + 1))
        if (( quota > 0 )); then pct="$(( used * 100 / quota ))%"; else pct='-'; fi
        st=''
        [[ $flag == Q ]] && st=" ${C_RED}QUOTA${C_RST}"
        printf ' %3s) %s%-18s%s %10s %10s %5s %9s%s\n' "$n" "$C_WHT" "${name:0:18}" "$C_RST" "$(fmt_bytes "$used")" \
            "$( (( quota > 0 )) && fmt_bytes "$quota" || echo '-')" "$pct" \
            "$( (( speed > 0 )) && echo "$speed" || echo '-')" "$st"
    done < <(tc_report "$kind")
    (( n )) || { ui_center "THERE ARE NO USERS YET" "$C_YLW"; return 1; }
    ui_sep
    printf ' %s\n' "${C_DIM}Speed limit in KB/s, each direction. Counts are updated every minute.${C_RST}"
}

tc_pick() {   # tc_pick KIND VAR
    if [[ $1 == ssh ]]; then pick_account "$2" 0; else m_xu_pick "$2"; fi
}
tc_kind_name() { [[ $1 == ssh ]] && echo "SSH/DROPBEAR" || echo "V2RAY/XRAY"; }

tc_info_ssh()  { tc_info ssh; }
tc_info_xray() { tc_info xray; }
tc_info() {
    local kind=$1 q s
    q=$(gb_to_bytes "${DEFAULT_QUOTA_GB:-0}" 2>/dev/null || echo 0)
    s=$(default_speed)
    ui_kv "Counting:" "$(st_onoff "${TRAFFIC_ON:-1}") (updated every minute by the guard)"
    ui_kv "New users:" "quota $( (( q > 0 )) && fmt_bytes "$q" || echo unlimited), speed $(fmt_speed "$s")"
    ui_kv "On renewal:" "$( [[ ${RESET_ON_RENEW:-1} == 1 ]] && echo "the count starts again" || echo "the count is kept")"
    if [[ $kind == ssh ]] && dropbear_installed 2>/dev/null && ! has_cmd conntrack; then
        warn "Dropbear traffic needs the conntrack tool: apt install conntrack"
    fi
    if [[ $kind == xray ]] && [[ ${TRAFFIC_ON:-1} == 1 ]] && ! jq -e '.api.listen' "$XRAY_CONF" > /dev/null 2>&1; then
        warn "Xray statistics start with the next Xray change or within a minute."
    fi
}

m_tc_usage() { tc_table "$1"; }
m_tc_quota() {
    local kind=$1 u gb
    clear 2>/dev/null; ui_title "SET A DATA QUOTA ($(tc_kind_name "$kind"))"
    tc_table "$kind" || return 0
    ui_line
    tc_pick "$kind" u || return 0
    ui_kv "Used now:" "$(tc_usage_text "$kind" "$u")"
    ask gb "DATA QUOTA IN GB (0 = unlimited)" "$(bytes_to_gb "$(tc_get "$kind" "$u" 2)")" || return
    tc_set_quota "$kind" "$u" "$gb" && ok "Quota of $u: $( [[ $gb =~ ^0*(\.0*)?$ ]] && echo unlimited || echo "$gb GB")."
}
m_tc_speed() {
    local kind=$1 u m
    clear 2>/dev/null; ui_title "SET A SPEED LIMIT ($(tc_kind_name "$kind"))"
    tc_table "$kind" || return 0
    ui_line
    tc_pick "$kind" u || return 0
    ask m "SPEED LIMIT IN KB/S (0 = unlimited)" "$(tc_get "$kind" "$u" 5)" || return
    tc_set_speed "$kind" "$u" "$m" && ok "Speed of $u: $(fmt_speed "$(tc_get "$kind" "$u" 5)") in each direction."
}
m_tc_reset() {
    local kind=$1 u
    clear 2>/dev/null; ui_title "RESET A USER'S DATA COUNT"
    tc_table "$kind" || return 0
    ui_line
    tc_pick "$kind" u || return 0
    confirm "Start the data count of $u again from zero?" && tc_reset "$kind" "$u"
}
m_tc_reset_all() { confirm "Start the data count of EVERY $(tc_kind_name "$1") user again?" && tc_reset "$1" --all; }
m_tc_toggle() {
    set_config TRAFFIC_ON "$( [[ ${TRAFFIC_ON:-1} == 1 ]] && echo 0 || echo 1 )" || return
    tc_enforce
    declare -F xray_enforce > /dev/null && xray_enforce
    ok "Traffic counting is now $(st_onoff "$TRAFFIC_ON")."
}
m_tc_defquota() {
    local v
    ask v "Quota for new users in GB (0 = unlimited)" "${DEFAULT_QUOTA_GB:-0}" || return
    gb_to_bytes "$v" > /dev/null || { err "Enter a number of GB, e.g. 50 or 0.5."; return 1; }
    set_config DEFAULT_QUOTA_GB "$v" && ok "Saved. Existing users keep their quota."
}
m_tc_defspeed() {
    local v k
    ask v "Speed for new users in KB/s (0 = unlimited)" "$(default_speed)" || return
    k=$(speed_value "$v") || { err "Enter 0 or a speed of $SPEED_MIN-$SPEED_MAX KB/s."; return 1; }
    set_config DEFAULT_SPEED_KBPS "$k" && ok "Saved. Existing users keep their speed limit."
}
m_tc_renew() { set_config RESET_ON_RENEW "$( [[ ${RESET_ON_RENEW:-1} == 1 ]] && echo 0 || echo 1 )"; }
m_tc_notes() {
    info "Counts include upload and download and are updated every minute."
    info "When a user reaches the quota, SSH accounts are locked and their"
    info "sessions closed; Xray users are left out of the configuration."
    info "Reset the count (or renew, if 'new count on renewal' is on) to let them in again."
    info "A speed limit is in KB/s (as phone speed meters show; 1 MB/s = 1024"
    info "KB/s) and applies to upload and download separately."
    info "Hysteria2 and OpenVPN logins with panel accounts are not counted yet;"
    info "a locked account cannot log in there either."
}

tc_menu() {   # tc_menu ssh|xray
    local kind=${1:-ssh}
    while menu_show "TRAFFIC CONTROL ($(tc_kind_name "$kind"))" "tc_info_$kind" \
        "DATA USED BY EACH USER|m_tc_usage $kind" \
        "SET A DATA QUOTA|m_tc_quota $kind" \
        "SET A SPEED LIMIT|m_tc_speed $kind" \
        "RESET A USER'S DATA COUNT|m_tc_reset $kind" \
        "RESET EVERY USER'S DATA COUNT|m_tc_reset_all $kind" \
        - \
        "TRAFFIC COUNTING $(st_onoff "${TRAFFIC_ON:-1}")|!m_tc_toggle" \
        "QUOTA FOR NEW USERS: $( [[ ${DEFAULT_QUOTA_GB:-0} =~ ^0*(\.0*)?$ ]] && echo unlimited || echo "${DEFAULT_QUOTA_GB} GB")|m_tc_defquota" \
        "SPEED FOR NEW USERS: $(fmt_speed "$(default_speed)")|m_tc_defspeed" \
        "NEW COUNT ON RENEWAL $(st_onoff "${RESET_ON_RENEW:-1}")|!m_tc_renew" \
        "@Notes|m_tc_notes"
    do :; done
}
