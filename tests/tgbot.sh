# shellcheck shell=bash
# Telegram bot tests, sourced by tests/run.sh (uses check/t_ok/t_fail,
# section, LIB, drive, no_errors). The bot talks to tests/fake-telegram.py,
# a stand-in for the Bot API; messages are injected as if sent from Telegram.

TG_FAKE_PORT=8095
TG_TEST_TOKEN=123456789:AAtest_token_for_vpspanel_tests_00000
TG_ADMIN=1001
TG_STRANGER=2002

# tgx_msg FROM TEXT [CHAT_TYPE] - a message to the bot.
tgx_msg() {
    curl -s -m 5 -H 'Content-Type: application/json' -o /dev/null \
        -d "$(jq -cn --arg f "$1" --arg t "$2" --arg c "${3:-private}" '{from: ($f|tonumber), text: $t, chat_type: $c, name: "Admin", username: "adm"}')" \
        "http://127.0.0.1:$TG_FAKE_PORT/test/message"
}
tgx_cb() {
    curl -s -m 5 -H 'Content-Type: application/json' -o /dev/null \
        -d "$(jq -cn --arg f "$1" --arg d "$2" '{from: ($f|tonumber), data: $d, message_id: 7}')" \
        "http://127.0.0.1:$TG_FAKE_PORT/test/callback"
}
tgx_sent()  { curl -s -m 5 "http://127.0.0.1:$TG_FAKE_PORT/test/sent"; }
tgx_clear() { curl -s -m 5 -X POST -o /dev/null "http://127.0.0.1:$TG_FAKE_PORT/test/clear"; }
# tgx_wait JQ-FILTER [SECONDS] - until a sent message matches; prints it.
tgx_wait() {
    local i
    for (( i = 0; i < ${2:-25} * 2; i++ )); do
        tgx_sent | jq -e "[.[] | select($1)] | if length > 0 then .[-1] else empty end" 2>/dev/null && return 0
        sleep 0.5
    done
    echo "no message matched: $1"; tgx_sent | jq -c '.[-3:]'; return 1
}
# tgx_ask FROM TEXT FILTER - clear, send, wait for the reply.
tgx_ask() { tgx_clear; tgx_msg "$1" "$2"; tgx_wait "$3" "${4:-25}"; }
export -f tgx_msg tgx_cb tgx_sent tgx_clear tgx_wait tgx_ask
export TG_FAKE_PORT TG_TEST_TOKEN TG_ADMIN TG_STRANGER

tgbot_tests() {
    local v=vpspanel fake n
    section "Telegram bot"
    python3 "$ROOT/tests/fake-telegram.py" "$TG_FAKE_PORT" "$TG_TEST_TOKEN" > /tmp/vpsp-fake-telegram.log 2>&1 & fake=$!
    for n in $(seq 40); do tgx_sent > /dev/null 2>&1 && break; sleep 0.5; done
    $v delete t_bot > /dev/null 2>&1; $v delete t_bot2 > /dev/null 2>&1
    check "wrong token refused"                 bash -c "$LIB; tg_set API_URL http://127.0.0.1:$TG_FAKE_PORT; ! tg_install 123456789:AAwrong_token_wrong_token_wrong_00000 $TG_ADMIN 2>/dev/null && ! systemctl is-active --quiet vpspanel-tgbot"
    check "admin found from a /start message"  bash -c "$LIB; tgx_msg $TG_ADMIN /start; tg_senders $TG_TEST_TOKEN | grep -qx '$TG_ADMIN Admin @adm'"
    check "bot installed and running"           bash -c "$LIB; tg_install $TG_TEST_TOKEN $TG_ADMIN > /dev/null && sleep 2 && systemctl is-active --quiet vpspanel-tgbot && journalctl -u vpspanel-tgbot --no-pager | grep -q 'bot @vpsp_test_bot ready'"
    check "settings file is root-only, token not in the bot's command line, environment or log" bash -c "p=\$(systemctl show -p MainPID --value vpspanel-tgbot); [[ \$(stat -c '%U %a' /etc/vpspanel/tgbot.conf) == 'root 600' && \$p -gt 0 ]] && ! tr '\\0' '\\n' < /proc/\$p/cmdline | grep -qF '$TG_TEST_TOKEN' && ! tr '\\0' '\\n' < /proc/\$p/environ | grep -qF '$TG_TEST_TOKEN' && ! journalctl -u vpspanel-tgbot --no-pager | grep -qF '$TG_TEST_TOKEN'"
    check "/help answers with the commands and buttons" bash -c "tgx_ask $TG_ADMIN /help '.chat_id == $TG_ADMIN and (.text | test(\"VPSPanel bot\")) and (.reply_markup.keyboard != null)' > /dev/null"
    check "strangers are refused (told their ID only)" bash -c "tgx_ask $TG_STRANGER '/create t_bot Bot12345 3 2' '.chat_id == $TG_STRANGER and (.text | test(\"private. Your Telegram ID: <code>$TG_STRANGER\"))' > /dev/null && sleep 2 && ! id t_bot 2>/dev/null"
    check "group chats are ignored"             bash -c "tgx_clear; tgx_msg $TG_ADMIN /help group; sleep 4; [[ \$(tgx_sent | jq length) == 0 ]]"
    check "/create makes the account and sends the details" bash -c "tgx_ask $TG_ADMIN '/create t_bot Bot12345 3 2' '.text | test(\"Account created\")' | jq -r .text | grep -q 'Password:     Bot12345' && $v info t_bot | grep -q '^Login limit: 2'"
    check "/create step by step"                bash -c "tgx_ask $TG_ADMIN /create '.text | test(\"user name\")' > /dev/null && tgx_ask $TG_ADMIN t_bot2 '.text | test(\"password\")' > /dev/null && tgx_ask $TG_ADMIN Pass9999 '.text | test(\"days\")' > /dev/null && tgx_ask $TG_ADMIN 4 '.text | test(\"connections\")' > /dev/null && tgx_ask $TG_ADMIN 1 '.text | test(\"Account created\")' > /dev/null && $v info t_bot2 | grep -q '^Login limit: 1'"
    check "/cancel stops the questions"         bash -c "tgx_ask $TG_ADMIN /create '.text | test(\"user name\")' > /dev/null && tgx_ask $TG_ADMIN /cancel '.text == \"Cancelled.\"' > /dev/null && tgx_ask $TG_ADMIN t_nobot '.text | test(\"Unknown command\")' > /dev/null"
    check "buttons run commands (Accounts)"     bash -c "tgx_ask $TG_ADMIN Accounts '.text | test(\"t_bot2\")' > /dev/null"
    check "/renew, /lock, /unlock, /limit, /passwd" bash -c "tgx_ask $TG_ADMIN '/renew t_bot 10' '.text | test(\"Renewed\")' > /dev/null && $v info t_bot | grep -q \"^Expires: *\$(date -d '+10 days' +%F) \" && tgx_ask $TG_ADMIN '/lock t_bot' '.text | test(\"Locked\")' > /dev/null && $v info t_bot | grep -q 'LOCKED' && tgx_ask $TG_ADMIN '/unlock t_bot' '.text | test(\"Unlocked\")' > /dev/null && tgx_ask $TG_ADMIN '/limit t_bot 3' '.text | test(\"set to 3\")' > /dev/null && tgx_ask $TG_ADMIN '/passwd t_bot NewPass77' '.text | test(\"Password changed\")' > /dev/null && timeout 6 sshpass -p NewPass77 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -N t_bot@127.0.0.1 < /dev/null > /dev/null 2>&1; [[ \$? == 124 ]]"
    check "/quota, /speed, /traffic, /reset"    bash -c "tgx_ask $TG_ADMIN '/quota t_bot 5' '.text | test(\"5.00 GB\")' > /dev/null && tgx_ask $TG_ADMIN '/speed t_bot 300' '.text | test(\"300 KB/s\")' > /dev/null && tgx_ask $TG_ADMIN '/traffic' '.text | test(\"t_bot \")' > /dev/null && tgx_ask $TG_ADMIN '/reset t_bot' '.text | test(\"t_bot\")' > /dev/null && $v speed t_bot 0 > /dev/null && $v quota t_bot 0 > /dev/null"
    check "/key sends the private key as a file" bash -c "m=\$(tgx_ask $TG_ADMIN '/key t_bot' '.method == \"sendDocument\"') && [[ \$(jq -r .file_name <<< \"\$m\") == t_bot.key ]] && diff <(jq -r .file <<< \"\$m\" | sed '/^\$/d') <(sed '/^\$/d' /root/vpspanel-keys/t_bot.key) && jq -r .caption <<< \"\$m\" | grep -q 'RSA 3072' && tgx_ask $TG_ADMIN '/delkey t_bot' '.text | test(\"removed\")' > /dev/null && ! $v keys | grep -q '^t_bot '"
    check "/details shows the connection details" bash -c "tgx_ask $TG_ADMIN '/details t_bot' '.text | test(\"SSH ports:\")' > /dev/null"
    check "/status shows server, network and accounts" bash -c "tgx_ask $TG_ADMIN /status '.text | test(\"CPU load\") and test(\"Incoming:\") and test(\"Accounts:\")' > /dev/null"
    check "bad input gets a usage line or an error" bash -c "tgx_ask $TG_ADMIN '/renew t_bot' '.text | test(\"Usage: /renew USER DAYS\")' > /dev/null && tgx_ask $TG_ADMIN '/renew nobody_x 5' '.text | test(\"Failed\")' > /dev/null && tgx_ask $TG_ADMIN '/lock t_bot; reboot' '.text | test(\"Usage\")' > /dev/null"
    check "/delete asks first; only an admin's Yes deletes" bash -c "tgx_ask $TG_ADMIN '/delete t_bot' '.reply_markup.inline_keyboard[0][0].callback_data == \"del:t_bot\"' > /dev/null && tgx_cb $TG_STRANGER del:t_bot && sleep 3 && id t_bot > /dev/null && tgx_clear && tgx_cb $TG_ADMIN del:t_bot && tgx_wait '.method == \"editMessageText\" and (.text | test(\"Deleted\"))' > /dev/null && ! id t_bot 2>/dev/null"
    check "admins can be added and removed"     bash -c "$LIB; tg_add_admin 3003 > /dev/null && [[ \$(tg_get ADMINS) == $TG_ADMIN,3003 ]] && sleep 3 && tgx_ask 3003 /id '.chat_id == 3003 and (.text | test(\"Your Telegram ID: <code>3003\"))' > /dev/null && tg_del_admin 3003 > /dev/null && ! tg_del_admin $TG_ADMIN 2>/dev/null && [[ \$(tg_get ADMINS) == $TG_ADMIN ]]"
    check "test message reaches the admins"     bash -c "$LIB; tgx_clear; tg_notify 'hello admins' && tgx_wait '.chat_id == $TG_ADMIN and .text == \"hello admins\"' > /dev/null"
    n=$(drive x; grep -oE '\[[0-9]+\]> API AND BOTS' /tmp/vpsp-drive.out | grep -oE '[0-9]+' | head -n1)
    check "bot screen opens"                    bash -c "drive $n 2 9 k 0 0 x && no_errors && grep -q 'TELEGRAM BOT' /tmp/vpsp-drive.out && grep -q '@vpsp_test_bot' /tmp/vpsp-drive.out && grep -q 'private chat' /tmp/vpsp-drive.out"
    check "bot removed"                         bash -c "$LIB; tg_uninstall > /dev/null && [[ ! -e /etc/vpspanel/tgbot.conf && ! -e /etc/systemd/system/vpspanel-tgbot.service ]] && ! systemctl is-active --quiet vpspanel-tgbot"
    $v delete t_bot > /dev/null 2>&1; $v delete t_bot2 > /dev/null 2>&1
    kill "$fake" 2> /dev/null; wait "$fake" 2> /dev/null
}
