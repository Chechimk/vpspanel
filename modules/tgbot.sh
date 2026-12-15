# shellcheck shell=bash
# vpspanel module: Telegram bot (bin/vpspanel-tgbot) to manage accounts from
# Telegram. The bot token and the admins' Telegram IDs are kept in
# $TG_CONF (root only). The token never appears on a command line: curl reads
# the request URL from its standard input.

TG_CONF=$VPSP_ETC/tgbot.conf
TG_UNIT=/etc/systemd/system/vpspanel-tgbot.service
TG_TOKEN_RE='^[0-9]{5,15}:[A-Za-z0-9_-]{30,64}$'

tg_installed() { [[ -f $TG_UNIT && -f $TG_CONF ]]; }
tg_get() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print }' "$TG_CONF" 2>/dev/null; }
tg_set() {
    local tmp
    mkdir -p "$VPSP_ETC"
    tmp=$(umask 077; mktemp "$VPSP_ETC/.tgbot.XXXXXX") || return 1
    { grep -v "^$1=" "$TG_CONF" 2>/dev/null; printf '%s=%s\n' "$1" "$2"; } > "$tmp"
    chmod 600 "$tmp" && mv -f "$tmp" "$TG_CONF"
}
tg_admins() { tg_get ADMINS | tr ', ' '\n\n' | grep -E '^[0-9]+$'; }
tg_api_url() { local u; u=$(tg_get API_URL); echo "${u:-https://api.telegram.org}"; }

# tg_call TOKEN METHOD [JSON] - Bot API request; prints the JSON answer.
tg_call() {
    local url
    url="$(tg_api_url)/bot$1/$2"
    printf 'url = "%s"\n' "$url" | curl -sS -m 30 -K - -H 'Content-Type: application/json' -d "${3:-{\}}" 2>/dev/null
}

# tg_bot_name TOKEN - "@name" when the token is valid.
tg_bot_name() {
    local r
    r=$(tg_call "$1" getMe) || return 1
    jq -e '.ok' <<< "$r" > /dev/null 2>&1 || return 1
    jq -r '"@" + .result.username' <<< "$r"
}

# tg_senders TOKEN - "id name" of everyone who wrote to the bot privately.
tg_senders() {
    tg_call "$1" getUpdates '{"timeout":0,"allowed_updates":["message"]}' \
        | jq -r '[.result[]? | .message | select(.chat.type == "private") | .from
                  | "\(.id) \(.first_name // "")\(if .username then " @" + .username else "" end)"] | unique[]' 2>/dev/null
}

tg_write_unit() {
    cat > "$TG_UNIT" <<UNIT
[Unit]
Description=vpspanel Telegram bot
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=/usr/bin/python3 $VPSP_HOME/bin/vpspanel-tgbot
Restart=always
RestartSec=10
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
}

# tg_install TOKEN ADMIN_ID - save the settings and start the bot.
tg_install() {
    local token=$1 admin=$2 name
    has_systemd || { err "The Telegram bot requires systemd."; return 1; }
    has_cmd python3 || apt_install python3 || return 1
    has_cmd curl && has_cmd jq || apt_install curl jq || return 1
    [[ $token =~ $TG_TOKEN_RE ]] || { err "That does not look like a bot token (123456789:ABC...)."; return 1; }
    [[ $admin =~ ^[0-9]{3,15}$ ]] || { err "The admin must be a Telegram user ID (a number)."; return 1; }
    name=$(tg_bot_name "$token") || { err "Telegram did not accept the token (or the server cannot reach api.telegram.org)."; return 1; }
    tg_set TOKEN "$token" && tg_set ADMINS "$admin" || return 1
    tg_write_unit
    systemctl enable vpspanel-tgbot > /dev/null 2>&1
    systemctl restart vpspanel-tgbot || { err "The bot did not start. See: journalctl -u vpspanel-tgbot"; return 1; }
    log_event "tgbot: installed ($name, admin $admin)"
    ok "Telegram bot $name is running. Send it /help."
}

tg_add_admin() {
    [[ $1 =~ ^[0-9]{3,15}$ ]] || { err "A Telegram user ID is a number."; return 1; }
    tg_admins | grep -qx "$1" && { warn "$1 is already an admin."; return 0; }
    tg_set ADMINS "$( { tg_admins; echo "$1"; } | paste -sd, -)" || return 1
    systemctl try-restart vpspanel-tgbot > /dev/null 2>&1
    log_event "tgbot: admin $1 added"
}

tg_del_admin() {
    tg_admins | grep -qx "$1" || { err "$1 is not an admin."; return 1; }
    [[ $(tg_admins | grep -c .) -gt 1 ]] || { err "The bot needs at least one admin."; return 1; }
    tg_set ADMINS "$(tg_admins | grep -vx "$1" | paste -sd, -)" || return 1
    systemctl try-restart vpspanel-tgbot > /dev/null 2>&1
    log_event "tgbot: admin $1 removed"
}

# tg_notify TEXT - message every admin (test message).
tg_notify() {
    local a token rc=0
    token=$(tg_get TOKEN)
    for a in $(tg_admins); do
        tg_call "$token" sendMessage "$(jq -cn --arg c "$a" --arg t "$1" '{chat_id: ($c | tonumber), text: $t}')" \
            | jq -e '.ok' > /dev/null 2>&1 || rc=1
    done
    return $rc
}

tg_uninstall() {
    systemctl disable --now vpspanel-tgbot > /dev/null 2>&1 || true
    rm -f "$TG_UNIT" "$TG_CONF"
    systemctl daemon-reload
    log_event "tgbot: removed"
    ok "The Telegram bot was removed."
}

# ------------------------------------------------------------------- menu ---
tg_info() {
    if tg_installed; then
        ui_kv "Status:" "$(fmt_state "$(systemctl is-active vpspanel-tgbot 2>/dev/null)")"
        ui_kv "Bot:" "$(tg_bot_name "$(tg_get TOKEN)" || echo '(not reachable)')"
        ui_kv "Admins:" "$(tg_admins | paste -sd' ' -)"
    else
        ui_kv "Status:" "$(fmt_state "not installed")"
    fi
}

m_tg_install() {
    local token name admin ans line
    local -a found
    clear 2>/dev/null; ui_title "TELEGRAM BOT"
    info "1. In Telegram, open @BotFather, send /newbot and follow the steps."
    info "2. BotFather gives you a token like 123456789:ABCdef... Paste it here."
    ui_sep
    ask_secret token "Bot token (hidden)" || return 0
    token=$(printf '%s' "$token" | tr -d '[:space:]')
    [[ -n $token ]] || return 0
    [[ $token =~ $TG_TOKEN_RE ]] || { err "That does not look like a bot token."; return 1; }
    name=$(tg_bot_name "$token") || { err "Telegram did not accept the token (or the server cannot reach api.telegram.org)."; return 1; }
    ok "Bot found: $name"
    # The running bot would take the messages we are looking for.
    systemctl stop vpspanel-tgbot > /dev/null 2>&1
    ui_sep
    info "3. Open $name in Telegram and send it /start (from the account that"
    info "   will manage the panel). Then press Enter here."
    read -r _ || return 0
    mapfile -t found < <(tg_senders "$token")
    admin=''
    if (( ${#found[@]} == 1 )); then
        confirm "Use ${found[0]#* } (ID ${found[0]%% *}) as the admin?" && admin=${found[0]%% *}
    elif (( ${#found[@]} > 1 )); then
        local i=0
        for line in "${found[@]}"; do i=$((i + 1)); printf '  %s[%d]%s %s (ID %s)\n' "$C_GRN" "$i" "$C_RST" "${line#* }" "${line%% *}"; done
        ask ans "Admin number" 1 || return 0
        valid_int "$ans" 1 "${#found[@]}" && admin=${found[ans - 1]%% *}
    else
        warn "No message reached the bot yet."
    fi
    [[ -n $admin ]] || ask admin "Your Telegram user ID (a number)" || return 0
    tg_install "$token" "$admin" || return 1
    tg_notify "VPSPanel bot is ready on $(hostname). Send /help for the commands." || warn "The welcome message could not be sent."
}

m_tg_admin_add() {
    local id
    info "The new admin sends /id to the bot; it answers with their ID."
    ask id "Telegram user ID to add" || return 0
    [[ -n $id ]] && tg_add_admin "$id" && ok "Admin $id added."
}
m_tg_admin_del() {
    local id
    ui_kv "Admins:" "$(tg_admins | paste -sd' ' -)"
    ask id "Telegram user ID to remove" || return 0
    [[ -n $id ]] && tg_del_admin "$id" && ok "Admin $id removed."
}
m_tg_test() { tg_notify "Test message from VPSPanel on $(hostname)." && ok "Sent to every admin." || err "Sending failed. See: journalctl -u vpspanel-tgbot"; }
m_tg_log() { follow_log journalctl -u vpspanel-tgbot -n 40 -f --no-pager; }
m_tg_remove() { confirm "Remove the Telegram bot?" && tg_uninstall; }
m_tg_notes() {
    info "Only the admins (Telegram user IDs) can use the bot, and only in a"
    info "private chat with it. Anyone else is just told their own ID."
    info "Commands: /create /trial /renew /delete /passwd /limit /lock /unlock"
    info "/info /details /list /online /traffic /quota /speed /reset /key /delkey"
    info "/status /id /cancel. Send /help to the bot for the details."
    info "The bot connects out to api.telegram.org; no port is opened."
}

tg_menu() {
    local -a items
    while true; do
        if tg_installed; then
            items=("CHANGE BOT TOKEN OR ADMIN|m_tg_install" "ADD AN ADMIN|m_tg_admin_add" "REMOVE AN ADMIN|m_tg_admin_del" -
                   "START / STOP BOT|toggle_service vpspanel-tgbot" "RESTART BOT|restart_service vpspanel-tgbot"
                   "SEND A TEST MESSAGE|m_tg_test" "BOT LOG|m_tg_log" -
                   "REMOVE BOT|m_tg_remove")
        else
            items=("INSTALL TELEGRAM BOT|m_tg_install")
        fi
        menu_show "TELEGRAM BOT" tg_info "${items[@]}" "@NOTES|m_tg_notes" || return 0
    done
}
