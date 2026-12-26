# shellcheck shell=bash
# Traffic control tests, sourced by tests/run.sh (uses check/t_ok/t_fail,
# section, LIB, drive, no_errors). Real downloads go through real SSH,
# Dropbear and Xray tunnels; counts are read back from the panel.

TC_WWW=/root/tc-www
TC_PORT=8090

# tc_fetch SSHPORT USER PASS FILE - download FILE from the local test web
# server through an SSH tunnel; prints "bytes seconds".
tc_fetch() {
    local lp=$(( 19000 + RANDOM % 900 )) pid r
    timeout 120 sshpass -p "$3" ssh -p "$1" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o PreferredAuthentications=password -o PubkeyAuthentication=no \
        -N -L "$lp:127.0.0.1:$TC_PORT" "$2@127.0.0.1" 2>/dev/null & pid=$!
    sleep 3
    curl -s -m 90 -o /dev/null -w '%{size_download} %{time_total}\n' "http://127.0.0.1:$lp/$4"; r=$?
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    return $r
}
# tc_hold SSHPORT USER PASS - keep a tunnel session open in the background.
tc_hold() {
    timeout 120 sshpass -p "$3" ssh -p "$1" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o PreferredAuthentications=password -o PubkeyAuthentication=no -N "$2@127.0.0.1" < /dev/null > /dev/null 2>&1 &
}
tc_used_of()   { bash -c "$LIB; tc_used $1 $2"; }
tc_min_used()  { local u; u=$(tc_used_of "$1" "$2"); echo "used: $u"; (( u >= $3 )); }
tc_status()    { vpspanel info "$1" | awk '/^Status:/ {print $2}'; }
# tc_win KIND USER - "1h 12h today yesterday week" bytes from the report data.
tc_win()       { bash -c "$LIB; tc_windows $1" | awk -v u="$2" '$1 == u { print $2, $3, $4, $5, $6 }'; }
export -f tc_fetch tc_hold tc_used_of tc_min_used tc_status tc_win
export TC_WWW TC_PORT

traffic_tests() {
    local v=vpspanel
    section "Traffic control: SSH accounts (OpenSSH)"
    command -v sshpass > /dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q sshpass > /dev/null
    mkdir -p "$TC_WWW"
    head -c 3000000 /dev/urandom > "$TC_WWW/f3"
    head -c 2000000 /dev/urandom > "$TC_WWW/f2"
    (cd "$TC_WWW" && exec python3 -m http.server "$TC_PORT" --bind 127.0.0.1 > /dev/null 2>&1) & local web=$!
    sleep 1
    $v delete t_tc > /dev/null 2>&1; $v delete t_tc2 > /dev/null 2>&1
    $v create t_tc Traffic123 10 3 > /dev/null
    check "guard installs the counting rules"   bash -c 'vpspanel enforce && iptables -S VPSPANEL-TC-OUT | grep -q "vpsp/up/t_tc" && iptables -S INPUT | sed -n 2p | grep -q VPSPANEL-TC-IN'
    check "rules are not reinstalled every minute" bash -c 'a=$(iptables -S OUTPUT); vpspanel enforce; [[ $(iptables -S OUTPUT) == "$a" ]] && [[ $(iptables -L VPSPANEL-TC-OUT -v -x -n | wc -l) -ge 3 ]]'
    check "OpenSSH download is counted"         bash -c 'tc_fetch 22 t_tc Traffic123 f3 | grep -q "^3000000 " && vpspanel enforce && tc_min_used ssh t_tc 2900000'
    check "count survives a rule rebuild, high speeds install" bash -c 'b=$(tc_used_of ssh t_tc); for k in 6000 12207 1000000; do vpspanel speed t_tc $k 2>&1 | grep -q "could not" && exit 1; grep -q "hashlimit-above ${k}kb/s" /etc/vpspanel/traffic/.applied-iptables || exit 1; done; vpspanel speed t_tc 0 > /dev/null && vpspanel enforce && a=$(tc_used_of ssh t_tc) && echo "$b -> $a" && (( a >= b && a < b + 100000 ))'
    check "traffic, list and info show the count" bash -c 'vpspanel traffic t_tc | grep -qE "^t_tc +2\.[0-9]+ MB" && NO_COLOR=1 vpspanel list | grep -E "^t_tc " | grep -q "MB (no quota)" && vpspanel info t_tc | grep -q "^Data used:"'
    tc_hold 22 t_tc Traffic123; sleep 3
    check "quota used: account locked, session closed" bash -c 'vpspanel quota t_tc 0.001 > /dev/null; sleep 1; [[ $(tc_status t_tc) == LOCKED ]] && [[ $(vpspanel info t_tc | awk "/^Online:/ {print \$2}") == 0 ]]'
    check "login refused while over quota"      bash -c '! tc_fetch 22 t_tc Traffic123 f2 | grep -q "^2000000 "'
    check "unlock refused while over quota"     bash -c '! vpspanel unlock t_tc 2>&1 | grep -q "Unlocked" && vpspanel unlock t_tc 2>&1 | grep -q "used its data quota"'
    check "reset starts from zero and unlocks"  bash -c 'vpspanel reset-traffic t_tc > /dev/null && [[ $(tc_status t_tc) == ACTIVE ]] && [[ $(tc_used_of ssh t_tc) == 0 ]]'
    check "guard locks during use"              bash -c 'tc_fetch 22 t_tc Traffic123 f2 > /dev/null; vpspanel enforce; [[ $(tc_status t_tc) == LOCKED ]] && grep -q "traffic: t_tc locked" /var/log/vpspanel.log'
    check "raising the quota unlocks"           bash -c 'vpspanel quota t_tc 1 > /dev/null && [[ $(tc_status t_tc) == ACTIVE ]]'
    check "renew starts a new count"            bash -c 'vpspanel renew t_tc 10 > /dev/null && [[ $(tc_used_of ssh t_tc) == 0 ]]'
    check "renew keeps the count when switched off" bash -c "$LIB; set_config RESET_ON_RENEW 0; tc_fetch 22 t_tc Traffic123 f2 > /dev/null; vpspanel enforce; vpspanel renew t_tc 10 > /dev/null; r=\$(tc_used ssh t_tc); set_config RESET_ON_RENEW 1; (( r > 1900000 ))"
    check "admin lock is not undone by a reset" bash -c 'vpspanel lock t_tc > /dev/null && vpspanel reset-traffic t_tc > /dev/null && [[ $(tc_status t_tc) == LOCKED ]] && vpspanel unlock t_tc > /dev/null'
    # A realistic packet size: loopback uses 64 KB packets, which makes policing coarse.
    ip link set lo mtu 1500
    # 2,000,000 bytes at 200 KB/s take at least 8.8 s when a user starts with
    # one second of the rate (no --hashlimit-burst); under 7.5 s means a
    # larger free start, which makes phone speed tests read over the limit.
    check "a lowered limit holds: 6000 then 200 KB/s (download)" bash -c 'vpspanel speed t_tc 6000 > /dev/null && vpspanel speed t_tc 200 > /dev/null && iptables -S VPSPANEL-TC-IN | grep -q "hashlimit-above 200kb/s" && read -r b s < <(tc_fetch 22 t_tc Traffic123 f2) && echo "$b bytes in $s s" && [[ $b == 2000000 ]] && awk -v s="$s" "BEGIN { exit !(s >= 7.5 && s <= 14) }"'
    check "without a limit it is fast again"    bash -c 'vpspanel speed t_tc 0 > /dev/null && read -r b s < <(tc_fetch 22 t_tc Traffic123 f2) && echo "$s s" && awk -v s="$s" "BEGIN { exit !(s < 3) }"'
    ip link set lo mtu 65536
    check "invalid values are refused"          bash -c '! vpspanel quota t_tc abc && ! vpspanel speed t_tc 0.01 && ! vpspanel speed t_tc 1.5 && ! vpspanel speed t_tc 7 && ! vpspanel speed t_tc 1000001 && ! vpspanel quota nosuchuser 5'
    check "new users get the default quota and speed" bash -c "$LIB; set_config DEFAULT_QUOTA_GB 5; set_config DEFAULT_SPEED_KBPS 1000; vpspanel create t_tc2 Traffic123 5 1 > /dev/null; q=\$(tc_get ssh t_tc2 2) s=\$(tc_get ssh t_tc2 5); set_config DEFAULT_QUOTA_GB 0; set_config DEFAULT_SPEED_KBPS 0; [[ \$q == 5368709120 && \$s == 1000 ]]"
    check "old Mbit/s default still applies (10 Mbit/s = 1220 KB/s)" bash -c "$LIB; set_config DEFAULT_SPEED_KBPS ''; set_config DEFAULT_SPEED_MBPS 10; vpspanel delete t_tc2 > /dev/null; vpspanel create t_tc2 Traffic123 5 1 > /dev/null; s=\$(tc_get ssh t_tc2 5); set_config DEFAULT_SPEED_MBPS 0; set_config DEFAULT_SPEED_KBPS 0; [[ \$s == 1220 ]]"
    check "speeds saved in kbit/s are converted once, same kernel rate" bash -c "$LIB; vpspanel speed t_tc2 244 > /dev/null; r=\$(iptables -S VPSPANEL-TC-IN | grep -c 'hashlimit-above 244kb/s'); f=\$(tc_file ssh); sed -i 's/^t_tc2:\\([^:]*:[^:]*:[^:]*\\):244:/t_tc2:\\1:2000:/' \$f; rm -f /etc/vpspanel/traffic/.speed-kbs; vpspanel enforce; [[ \$(tc_get ssh t_tc2 5) == 244 && -f /etc/vpspanel/traffic/.speed-kbs && \$r -ge 1 ]] && [[ \$(iptables -S VPSPANEL-TC-IN | grep -c 'hashlimit-above 244kb/s') == \$r ]] && vpspanel enforce && [[ \$(tc_get ssh t_tc2 5) == 244 ]]"
    check "deleting an account drops its count" bash -c "$LIB; vpspanel delete t_tc2 > /dev/null && ! grep -q '^t_tc2:' \$(tc_file ssh)"
    check "backup keeps quota and speed"        bash -c 'vpspanel quota t_tc 7 > /dev/null && vpspanel speed t_tc 300 > /dev/null && vpspanel backup /root/tc-backup.tar.gz > /dev/null && vpspanel delete t_tc > /dev/null && vpspanel restore /root/tc-backup.tar.gz > /dev/null && vpspanel traffic t_tc | grep -q "7.00 GB" && vpspanel traffic t_tc | grep -q "300 KB/s"'
    check "old backup (kbit/s) restores the same speed" bash -c 'd=$(mktemp -d) && tar -xzf /root/tc-backup.tar.gz -C $d && sed -i "s/^t_tc:\([0-9]*\):300:K$/t_tc:\1:2000/" $d/traffic && grep -q "^t_tc:[0-9]*:2000$" $d/traffic && tar -czf /root/tc-old.tar.gz -C $d VERSION accounts.db shadow traffic keys && vpspanel delete t_tc > /dev/null && vpspanel restore /root/tc-old.tar.gz > /dev/null && vpspanel traffic t_tc | grep -q "244 KB/s"; r=$?; rm -rf $d /root/tc-old.tar.gz; exit $r'
    rm -f /root/tc-backup.tar.gz
    check "account over its quota is locked"      bash -c 'tc_fetch 22 t_tc Traffic123 f2 | grep -q "^2000000 " && vpspanel enforce && vpspanel quota t_tc 0.001 > /dev/null && [[ $(tc_status t_tc) == LOCKED ]]'
    check "counting off removes every rule and quota lock" bash -c "$LIB; set_config TRAFFIC_ON 0 && vpspanel enforce && ! iptables -S VPSPANEL-TC-OUT 2>/dev/null && ! iptables -S OUTPUT | grep -q VPSPANEL-TC && [[ \$(tc_status t_tc) == ACTIVE ]]"
    check "counting on puts them back"          bash -c "$LIB; set_config TRAFFIC_ON 1 && vpspanel enforce && iptables -S VPSPANEL-TC-OUT | grep -q vpsp/up/t_tc && [[ \$(tc_status t_tc) == LOCKED ]] && vpspanel quota t_tc 7 > /dev/null && [[ \$(tc_status t_tc) == ACTIVE ]]"
    check "traffic control screens open"        bash -c 'drive 1 10 1 k 0 0 x && no_errors && grep -q "TRAFFIC CONTROL (SSH/DROPBEAR)" /tmp/vpsp-drive.out && grep -qE "t_tc +[0-9.]+ (B|KB|MB)" /tmp/vpsp-drive.out'
    check "quota set from the menu"             bash -c 'drive 1 10 2 t_tc 2.5 k 0 0 x && no_errors && vpspanel traffic t_tc | grep -q "2.50 GB"'
    check "speed set from the menu"             bash -c 'drive 1 10 3 t_tc 640 k 0 0 x && no_errors && vpspanel traffic t_tc | grep -q "640 KB/s" && grep -q "SPEED LIMIT IN KB/S" /tmp/vpsp-drive.out'

    section "Data usage report (SSH)"
    $v speed t_tc 0 > /dev/null; $v quota t_tc 0 > /dev/null
    check "traffic is recorded for the report"  bash -c 'tc_fetch 22 t_tc Traffic123 f2 | grep -q "^2000000 " && vpspanel enforce && read -r h1 h12 td yd wk < <(tc_win ssh t_tc) && echo "$h1 $h12 $td $wk" && (( h1 >= 1900000 && h12 >= h1 && td >= 1900000 && wk >= td ))'
    check "history is root-only"                bash -c '[[ $(stat -c "%U %a" /etc/vpspanel/traffic/ssh.hist) == "root 600" ]]'
    check "each window counts the right days"   bash -c "$LIB; read -r a1 a12 at ay aw < <(tc_win ssh t_tc); h=\$(tc_hist ssh); y=\$(( \$(tc_day_start 1) + 43200 )); echo \"\$y t_tc 1073741824 0\" >> \$h; echo \"\$(( \$(date +%s) - 3 * 86400 )) t_tc 0 2147483648\" >> \$h; echo \"\$(( \$(date +%s) - 10 * 86400 )) t_tc 5368709120 0\" >> \$h; echo \"\$(( \$(date +%s) - 7200 )) t_tc 1000 0\" >> \$h; read -r b1 b12 bt by bw < <(tc_win ssh t_tc); echo \"\$((b1-a1)) \$((b12-a12)) \$((bt-at)) \$((by-ay)) \$((bw-aw))\"; ey=1073741824 et=0; if (( \$(date +%s) - 7200 < \$(tc_day_start 0) )); then ey=1073742824; else et=1000; fi; (( b1 == a1 && b12 - a12 == 1000 && bt - at == et && by - ay == ey && bw - aw == 3221226472 ))"
    check "old readings are summed in 15-minute blocks, kept 8 days" bash -c "$LIB; h=\$(tc_hist ssh); t=\$(( \$(date +%s) - 40 * 3600 )); t=\$(( t - t % 900 )); for i in 1 2 3 4 5 6; do echo \"\$(( t + i * 60 )) t_tc 100 10\" >> \$h; done; w=\$(tc_win ssh t_tc); n=\$(wc -l < \$h); tc_locked _tc_hist_compact ssh; grep -q \"^\$t t_tc 600 60\$\" \$h && ! awk -v c=\$(( \$(date +%s) - 8 * 86400 )) '\$1 < c { f = 1 } END { exit !f }' \$h && (( \$(wc -l < \$h) < n )) && [[ \$(tc_win ssh t_tc) == \"\$w\" ]]"
    check "report shows every window and a total" bash -c 'NO_COLOR=1 vpspanel report > /tmp/rep.out; cat /tmp/rep.out | head -5; grep -qE "1HR +12HR +TODAY +YESTERDAY +WEEKLY" /tmp/rep.out && grep -qE "^ +[0-9]+\) t_tc +[0-9.]+[BKMG] " /tmp/rep.out && grep -qE "^ TOTAL " /tmp/rep.out && grep -qE " 1\.00G +[0-9.]+G$" /tmp/rep.out'
    check "report screen in SSH accounts (item 16)" bash -c 'drive 1 16 k 0 x && no_errors && grep -q "DATA USAGE REPORT (SSH/DROPBEAR)" /tmp/vpsp-drive.out && grep -q "t_tc" /tmp/vpsp-drive.out && grep -q "\[17\] SWITCH TO HWID" /tmp/vpsp-drive.out'

    section "Traffic control: Dropbear"
    check "Dropbear installed (port 2150)"      bash -c "$LIB; dropbear_install 2150 > /dev/null && command -v conntrack"
    $v speed t_tc 0 > /dev/null; $v quota t_tc 0 > /dev/null; $v reset-traffic t_tc > /dev/null; $v limit t_tc 3 > /dev/null
    check "Dropbear download is counted"        bash -c 'tc_fetch 2150 t_tc Traffic123 f3 | grep -q "^3000000 " && vpspanel enforce && tc_min_used ssh t_tc 2900000'
    tc_hold 2150 t_tc Traffic123; tc_hold 2150 t_tc Traffic123; sleep 4
    check "Dropbear sessions are seen (online)" bash -c 'vpspanel online | grep -qE "^t_tc +2 "'
    check "login limit closes the extra Dropbear session" bash -c 'vpspanel limit t_tc 1 > /dev/null; vpspanel enforce; sleep 1; vpspanel online | grep -qE "^t_tc +1 "'
    check "quota closes the Dropbear session"   bash -c 'vpspanel quota t_tc 0.001 > /dev/null; sleep 1; [[ $(tc_status t_tc) == LOCKED ]] && ! vpspanel online | grep -q "^t_tc "'
    $v quota t_tc 0 > /dev/null
    ip link set lo mtu 1500
    check "Dropbear speed limit 200 KB/s holds" bash -c 'vpspanel speed t_tc 200 > /dev/null && read -r b s < <(tc_fetch 2150 t_tc Traffic123 f2) && echo "$b bytes in $s s" && [[ $b == 2000000 ]] && awk -v s="$s" "BEGIN { exit !(s >= 7.5 && s <= 14) }"'
    ip link set lo mtu 65536
    check "Dropbear log still reaches the journal" bash -c 'journalctl -u vpspanel-dropbear -o cat --no-pager | grep -q "auth succeeded for .t_tc."'
    check "Dropbear removed"                    bash -c "$LIB; dropbear_remove > /dev/null"
    $v delete t_tc > /dev/null 2>&1
    check "rules follow deleted accounts"       bash -c 'vpspanel enforce && ! iptables -S VPSPANEL-TC-OUT | grep -q t_tc'
    check "deleting an account drops its history" bash -c '! grep -q " t_tc " /etc/vpspanel/traffic/ssh.hist'
    kill "$web" 2>/dev/null; wait "$web" 2>/dev/null
    rm -rf "$TC_WWW"
}

# Called at the end of xray_tests, while Xray is installed.
traffic_xray_tests() {
    section "Traffic control: Xray users"
    check "inbound and user for the traffic tests" bash -c "$LIB; xray_add_kv tag=x-tc addr=127.0.0.1 proto=vless method=websocket security=none port=8597 path=/tc > /dev/null && xray_user_add t_tcx 10 > /dev/null"
    check "statistics API is configured and listening" bash -c "jq -e '.api.listen == \"127.0.0.1:62790\" and .policy.levels[\"0\"].statsUserDownlink' /etc/vpspanel/xray/config.json && ss -ltn | grep -q '127.0.0.1:62790 '"
    check "guard does not restart Xray when nothing changed" bash -c 'vpspanel enforce; p=$(systemctl show -p MainPID --value vpspanel-xray); vpspanel enforce; vpspanel enforce; [[ $(systemctl show -p MainPID --value vpspanel-xray) == "$p" ]]'
    xt_bytes() {   # xt_bytes TAG USER BYTES - download BYTES through the user's client; prints "bytes seconds"
        . /dev/stdin <<< "$LIB"
        local pid
        xray_client_json "$2" "$1" | jq '.inbounds[0].port = 1091' > /root/xtc.json
        XRAY_LOCATION_ASSET=/usr/local/share/xray /usr/local/bin/xray run -c /root/xtc.json > /tmp/xtc.log 2>&1 & pid=$!
        sleep 3
        curl -s -m 90 -o /dev/null -w '%{size_download} %{time_total}\n' --socks5-hostname 127.0.0.1:1091 "https://speed.cloudflare.com/__down?bytes=$3"
        kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    }
    export -f xt_bytes
    check "Xray download is counted"            bash -c 'xt_bytes x-tc t_tcx 2000000 | grep -q "^2000000 " && vpspanel enforce && tc_min_used xray t_tcx 1950000'
    check "count kept across an Xray restart"   bash -c 'b=$(tc_used_of xray t_tcx); xt_bytes x-tc t_tcx 1000000 > /dev/null; . /dev/stdin <<< "$LIB"; xray_apply_users; vpspanel enforce; (( $(tc_used_of xray t_tcx) >= b + 950000 ))'
    check "quota used: user left out of every inbound" bash -c 'vpspanel quota t_tcx 0.001 --xray > /dev/null && ! jq -e "[.inbounds[].settings.clients[]?.email] | index(\"t_tcx\")" /etc/vpspanel/xray/config.json > /dev/null && ! xt_bytes x-tc t_tcx 100000 | grep -q "^100000 "'
    check "Xray users list shows the quota"     bash -c "$LIB; xray_user_table | grep -q 'QUOTA USED'"
    check "reset lets the user in again"        bash -c 'vpspanel reset-traffic t_tcx --xray > /dev/null && jq -e "[.inbounds[].settings.clients[]?.email] | index(\"t_tcx\")" /etc/vpspanel/xray/config.json > /dev/null && xt_bytes x-tc t_tcx 100000 | grep -q "^100000 "'
    check "speed limit adds a marked outbound"  bash -c 'vpspanel quota t_tcx 0 --xray > /dev/null && vpspanel speed t_tcx 200 --xray > /dev/null && jq -e ".outbounds[] | select(.tag == \"vpsp-lim-t_tcx\") | .streamSettings.sockopt.mark > 0" /etc/vpspanel/xray/config.json && iptables -S VPSPANEL-TC-IN | grep -q "hashlimit-name vpxd"'
    check "Xray speed limit 200 KB/s holds"     bash -c 'read -r b s < <(xt_bytes x-tc t_tcx 2000000) && echo "$b bytes in $s s" && [[ $b == 2000000 ]] && awk -v s="$s" "BEGIN { exit !(s >= 7.5 && s <= 16) }"'
    check "removing the limit removes the outbound" bash -c 'vpspanel speed t_tcx 0 --xray > /dev/null && ! jq -e ".outbounds[] | select(.tag == \"vpsp-lim-t_tcx\")" /etc/vpspanel/xray/config.json && ! iptables -S VPSPANEL-TC-IN | grep -q "hashlimit-name vpxd"'
    check "Xray traffic control screens open"   bash -c 'drive 3 13 9 1 k 0 0 0 x && no_errors && grep -q "TRAFFIC CONTROL (V2RAY/XRAY)" /tmp/vpsp-drive.out && grep -q "t_tcx" /tmp/vpsp-drive.out'
    check "Xray usage is in the report"          bash -c 'read -r h1 h12 td yd wk < <(tc_win xray t_tcx) && echo "$h1 $td" && (( h1 >= 1950000 && td >= h1 )) && NO_COLOR=1 vpspanel report --xray | grep -qE "^ +[0-9]+\) t_tcx "'
    check "Xray report screen (item 8)"         bash -c 'drive 2 8 k 0 x && no_errors && grep -q "DATA USAGE REPORT (V2RAY/XRAY)" /tmp/vpsp-drive.out && grep -q "t_tcx" /tmp/vpsp-drive.out'
    section "Lock/unlock V2Ray/Xray users"
    xin() { jq -e "[.inbounds[].settings.clients[]?.email] | index(\"$1\")" /etc/vpspanel/xray/config.json > /dev/null; }
    export -f xin
    check "locked user is left out and cannot connect" bash -c 'vpspanel lock t_tcx --xray | grep -q "Locked" && ! xin t_tcx && ! xt_bytes x-tc t_tcx 100000 | grep -q "^100000 "'
    check "lock shows in the list and the info"  bash -c "$LIB; xray_user_table | grep -q LOCKED && drive 2 4 t_tcx n n k 0 x && grep -qE 'Status: .*LOCKED' /tmp/vpsp-drive.out"
    check "lock survives the guard and a renewal" bash -c "$LIB; vpspanel enforce && xray_user_renew t_tcx 20 > /dev/null && vpspanel enforce && ! xin t_tcx"
    check "SSH lock of the same name is refused for Xray-only users" bash -c '! vpspanel lock t_tcx 2> /dev/null'
    check "unlock lets the user in again"       bash -c 'vpspanel unlock t_tcx --xray | grep -q "Unlocked" && xin t_tcx && xt_bytes x-tc t_tcx 100000 | grep -q "^100000 "'
    check "lock/unlock from the menu (item 7)"  bash -c 'drive 2 7 t_tcx k 0 x && no_errors && grep -q "USER LOCKED SUCCESSFULLY" /tmp/vpsp-drive.out && ! xin t_tcx && drive 2 7 t_tcx k 0 x && grep -q "USER UNLOCKED SUCCESSFULLY" /tmp/vpsp-drive.out && xin t_tcx'
    check "other Xray users keep working while one is locked" bash -c "$LIB; xray_user_add t_tcy 5 > /dev/null && vpspanel lock t_tcx --xray > /dev/null && xin t_tcy && xt_bytes x-tc t_tcy 100000 | grep -q '^100000 ' && xray_user_del t_tcy > /dev/null"
    check "deleting a locked user clears the lock" bash -c "$LIB; xray_user_del t_tcx > /dev/null && ! grep -qx t_tcx /etc/vpspanel/xray/locked && xray_user_add t_tcx 10 > /dev/null && xin t_tcx"
    check "removed user's count is dropped"     bash -c "$LIB; xray_user_del t_tcx > /dev/null && xray_remove_inbound x-tc > /dev/null && ! grep -q '^t_tcx:' \$(tc_file xray)"
    rm -f /root/xtc.json
}
