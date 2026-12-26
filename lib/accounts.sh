# shellcheck shell=bash
# vpspanel - SSH/VPN account management.
#
# Accounts are ordinary Linux users in the "$VPSP_GROUP" group, with no home
# directory and a non-login shell, so they can only open tunnels.
# Panel metadata lives in $VPSP_DB, one account per line:
#
#     username:expire_epoch:max_logins:created_epoch:kind
#
# kind is "normal" or "trial". Passwords are never stored by the panel.

# Process names that represent one client session. Dropbear serves tunnels
# from root processes; bin/vpspanel-dropbear-log records which account each
# one belongs to (tc_dropbear_pids in modules/traffic.sh).
VPSP_SESSION_RE='^(sshd|sshd-session|dropbear)$'

# -------------------------------------------------------------- database ---
db_init() {
    mkdir -p "$(dirname "$VPSP_DB")"
    [[ -f $VPSP_DB ]] || : > "$VPSP_DB"
    chmod 600 "$VPSP_DB"
}

db_get() {
    [[ -f $VPSP_DB ]] || return 1
    awk -F: -v u="$1" '$1 == u { print; found = 1 } END { exit !found }' "$VPSP_DB"
}

# db_field USER N  (1=user 2=expire 3=limit 4=created 5=kind)
db_field() { db_get "$1" | cut -d: -f"$2"; }

db_users() {
    [[ -f $VPSP_DB ]] || return 0
    cut -d: -f1 "$VPSP_DB" | grep -v '^$' || true
}

# db_put USER EXPIRE LIMIT CREATED KIND - insert or replace.
db_put() {
    db_init
    local tmp
    tmp=$(mktemp "${VPSP_DB}.XXXXXX") || return 1
    awk -F: -v u="$1" '$1 != u' "$VPSP_DB" > "$tmp"
    printf '%s:%s:%s:%s:%s\n' "$1" "$2" "$3" "$4" "$5" >> "$tmp"
    sort -t: -k1,1 -o "$tmp" "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$VPSP_DB"
}

db_del() {
    [[ -f $VPSP_DB ]] || return 0
    local tmp
    tmp=$(mktemp "${VPSP_DB}.XXXXXX") || return 1
    awk -F: -v u="$1" '$1 != u' "$VPSP_DB" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$VPSP_DB"
}

# ---------------------------------------------------------------- status ---
acct_is_panel()   { db_get "$1" > /dev/null; }
acct_os_exists()  { getent passwd "$1" > /dev/null; }

acct_is_locked() {
    local st
    st=$(passwd -S "$1" 2>/dev/null | awk '{print $2}')
    [[ $st == L || $st == LK ]]
}

acct_is_expired() {
    local exp
    exp=$(db_field "$1" 2) || return 1
    (( $(now_epoch) >= exp ))
}

# ACTIVE | EXPIRED | LOCKED
acct_status() {
    if acct_is_locked "$1"; then echo LOCKED
    elif acct_is_expired "$1"; then echo EXPIRED
    else echo ACTIVE
    fi
}

# "pid seconds-running" of every session (SSH or Dropbear) of a user.
acct_session_pids() {
    local p
    {
        ps -o pid=,etimes=,comm= -u "$1" 2>/dev/null | awk -v re="$VPSP_SESSION_RE" '$3 ~ re { print $1, $2 }'
        if declare -F tc_dropbear_pids > /dev/null; then
            for p in $(tc_dropbear_pids "$1"); do ps -o pid=,etimes= -p "$p" 2>/dev/null; done
        fi
    } | awk '!seen[$1]++ { print $1, $2 }'
}

# Number of open sessions (SSH or Dropbear) for a user.
acct_sessions() {
    local n
    n=$(acct_session_pids "$1" | grep -c .)
    echo "${n:-0}"
}

acct_kill_sessions() {
    pkill -KILL -u "$1" 2>/dev/null
    if declare -F tc_dropbear_pids > /dev/null; then
        tc_dropbear_pids "$1" | xargs -r kill -KILL 2>/dev/null
    fi
    return 0
}

# _hook FN ARGS... - call an optional module function (traffic, keys) if loaded.
_hook() { if declare -F "$1" > /dev/null; then "$@"; fi; return 0; }

# Fails with a message unless USER is an existing panel account.
_need_account() {
    acct_is_panel "$1" || { err "Account '$1' is not managed by the panel."; return 1; }
    acct_os_exists "$1" || { err "System user '$1' no longer exists. Use 'Repair accounts'."; return 1; }
}

# ----------------------------------------------------------------- write ---
# acct_create USER PASS EXPIRE_EPOCH LIMIT [KIND]
acct_create() {
    local user=$1 pass=$2 exp=$3 limit=$4 kind=${5:-normal}
    valid_username "$user"   || { err "Invalid username. Use 3-32 lowercase letters, digits, '_' or '-'."; return 1; }
    valid_password "$pass"   || { err "Invalid password. Use 4-64 characters with no spaces or ':'."; return 1; }
    valid_int "$limit" 0 999 || { err "Login limit must be 0-999 (0 = unlimited)."; return 1; }
    if acct_os_exists "$user"; then err "User '$user' already exists on this system."; return 1; fi
    _hook key_forget "$user"     # a key left by an earlier account of this name

    useradd -M -N -g "$VPSP_GROUP" -s "$VPSP_SHELL" -c "vpspanel" \
            -e "$(chage_date "$exp")" "$user" || { err "useradd failed."; return 1; }
    if ! printf '%s:%s\n' "$user" "$pass" | chpasswd; then
        userdel "$user" 2>/dev/null
        err "Setting the password failed."; return 1
    fi
    db_put "$user" "$exp" "$limit" "$(now_epoch)" "$kind"
    if declare -F tc_new_account > /dev/null; then tc_new_account ssh "$user"; fi
    log_event "create $user kind=$kind expires=$(fmt_date "$exp") limit=$limit"
}

acct_delete() {
    _need_account "$1" || return 1
    acct_kill_sessions "$1"
    _hook key_forget "$1"
    userdel -f "$1" 2>/dev/null || { err "userdel failed for '$1'."; return 1; }
    db_del "$1"
    if declare -F tc_forget > /dev/null; then tc_forget ssh "$1"; fi
    log_event "delete $1"
}

# acct_renew USER DAYS [extend] - new expiry = today + DAYS (as in ADMRufu).
# With "extend", DAYS are added to the current expiry when it is still valid.
acct_renew() {
    local user=$1 days=$2 mode=${3:-} cur base new
    _need_account "$user" || return 1
    valid_int "$days" 1 3650 || { err "Days must be 1-3650."; return 1; }
    cur=$(db_field "$user" 2)
    base=$(now_epoch)
    [[ $mode == extend ]] && (( cur > base )) && base=$cur
    new=$(expiry_from_days "$days" "$base")
    chage -E "$(chage_date "$new")" "$user" || return 1
    db_put "$user" "$new" "$(db_field "$user" 3)" "$(db_field "$user" 4)" normal
    if declare -F tc_on_renew > /dev/null; then tc_on_renew ssh "$user"; fi
    _hook key_sync "$user"
    log_event "renew $user +${days}d expires=$(fmt_date "$new")"
}

acct_set_password() {
    _need_account "$1" || return 1
    valid_password "$2" || { err "Invalid password. Use 4-64 characters with no spaces or ':'."; return 1; }
    printf '%s:%s\n' "$1" "$2" | chpasswd || return 1
    log_event "password $1"
}

acct_set_limit() {
    _need_account "$1" || return 1
    valid_int "$2" 0 999 || { err "Login limit must be 0-999 (0 = unlimited)."; return 1; }
    db_put "$1" "$(db_field "$1" 2)" "$2" "$(db_field "$1" 4)" "$(db_field "$1" 5)"
    log_event "limit $1 = $2"
}

acct_lock() {
    _need_account "$1" || return 1
    usermod -L "$1" || return 1
    _hook key_sync "$1"
    acct_kill_sessions "$1"
    log_event "lock $1"
}

acct_unlock() {
    _need_account "$1" || return 1
    if declare -F tc_over > /dev/null && tc_flagged ssh "$1" && tc_over ssh "$1"; then
        err "'$1' used its data quota ($(tc_usage_text ssh "$1"))."
        info "Reset its data count or raise its quota in Traffic control; that unlocks it."
        return 1
    fi
    usermod -U "$1" || return 1
    _hook key_sync "$1"
    log_event "unlock $1"
}

# Delete every expired account. Prints the names removed.
acct_purge_expired() {
    local u
    for u in $(db_users); do
        if acct_is_expired "$u"; then
            if acct_os_exists "$u"; then acct_kill_sessions "$u"; _hook key_forget "$u"; userdel -f "$u" 2>/dev/null; fi
            db_del "$u"
            log_event "purge-expired $u"
            echo "$u"
        fi
    done
}

# Drop database rows whose system user was removed outside the panel.
acct_repair() {
    local u
    for u in $(db_users); do
        if ! acct_os_exists "$u"; then
            db_del "$u"
            log_event "repair: dropped orphan $u"
            echo "$u"
        fi
    done
}

# ----------------------------------------------------------- enforcement ---
# Called every minute by vpspanel-guard: expire accounts on time,
# enforce login limits, and optionally delete long-expired accounts.
acct_enforce() {
    load_config
    local u exp limit n excess now
    now=$(now_epoch)
    for u in $(db_users); do
        acct_os_exists "$u" || continue
        exp=$(db_field "$u" 2)
        limit=$(db_field "$u" 3)

        if (( now >= exp )); then
            # Temporary users are removed as soon as their minutes run out.
            if [[ $(db_field "$u" 5) == trial ]]; then
                acct_kill_sessions "$u"; _hook key_forget "$u"; userdel -f "$u" 2>/dev/null; db_del "$u"
                log_event "expired temporary user $u deleted"
                continue
            fi
            if (( AUTO_DELETE_DAYS > 0 && now >= exp + AUTO_DELETE_DAYS * 86400 )); then
                acct_kill_sessions "$u"; _hook key_forget "$u"; userdel -f "$u" 2>/dev/null; db_del "$u"
                log_event "auto-delete $u (expired ${AUTO_DELETE_DAYS}+ days)"
                continue
            fi
            [[ $LIMIT_EXPIRED == 1 ]] || continue
            # Expire at the OS level (shadow field 8 = 0) once, then keep sessions closed.
            if [[ $(getent shadow "$u" | cut -d: -f8) != 0 ]]; then
                chage -E 0 "$u"
                _hook key_sync "$u"
                log_event "expired $u"
            fi
            acct_kill_sessions "$u"
            continue
        fi

        [[ $LIMIT_LOGINS == 1 ]] || continue
        (( limit > 0 )) || continue
        n=$(acct_sessions "$u")
        (( n > limit )) || continue
        excess=$(( n - limit ))
        # Close the newest sessions first, keeping the ones already connected.
        acct_session_pids "$u" | sort -k2,2n | head -n "$excess" | awk '{print $1}' \
            | xargs -r kill -KILL 2>/dev/null || true
        log_event "limit $u: closed $excess session(s) over limit $limit"
    done
    _hook key_sync_all
    [[ $AUTO_BACKUP == 1 ]] && acct_auto_backup
    return 0
}

# One automatic backup per day, keeping the newest 7 automatic ones.
acct_auto_backup() {
    local today f
    today=$(date +%Y%m%d)
    compgen -G "$VPSP_BACKUP_DIR/vpspanel-backup-auto-$today-*.tar.gz" > /dev/null && return 0
    [[ -n $(db_users) ]] || return 0
    mkdir -p "$VPSP_BACKUP_DIR" && chmod 700 "$VPSP_BACKUP_DIR"
    acct_backup "$VPSP_BACKUP_DIR/vpspanel-backup-auto-$today-$(date +%H%M%S).tar.gz" || return 1
    ls -1t "$VPSP_BACKUP_DIR"/vpspanel-backup-auto-*.tar.gz 2>/dev/null | tail -n +8 | while IFS= read -r f; do rm -f "$f"; done
}

# acct_import_admrufu FILE - create accounts from an ADMRufu2.0 user backup
# (*.admrufu, JSON {"ssh": {"name": {"pass", "expira": "YYYY-MM-DD", "conecciones"}}}).
# Existing users are skipped. The plain-text passwords are only passed to chpasswd.
acct_import_admrufu() {
    local in=$1 user pass expira limit exp created=0 skipped=0
    [[ -f $in ]] || { err "File not found: $in"; return 1; }
    has_cmd jq || apt_install jq || return 1
    jq -e '.ssh | type == "object"' "$in" > /dev/null 2>&1 || { err "Not an ADMRufu user backup (no \"ssh\" object)."; return 1; }
    while IFS=$'\t' read -r user pass expira limit; do
        if ! valid_username "$user"; then warn "Skipping '$user': name not allowed."; skipped=$((skipped+1)); continue; fi
        if acct_os_exists "$user"; then warn "Skipping '$user': user already exists."; skipped=$((skipped+1)); continue; fi
        [[ $limit =~ ^[0-9]+$ ]] || limit=$DEFAULT_LIMIT
        if [[ $expira =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && exp=$(date -d "$expira 23:59:59" +%s 2>/dev/null); then :; else
            warn "Skipping '$user': unreadable expiry '$expira'."; skipped=$((skipped+1)); continue
        fi
        if acct_create "$user" "$pass" "$exp" "$limit" normal; then created=$((created+1)); else skipped=$((skipped+1)); fi
    done < <(jq -r '.ssh | to_entries[] | [.key, (.value.pass // ""), (.value.expira // ""), ((.value.conecciones // "") | tostring)] | @tsv' "$in")
    log_event "import-admrufu <- $in created=$created skipped=$skipped"
    ok "Imported $created account(s), skipped $skipped."
}

# Delete every panel account. Prints the names removed.
acct_delete_all() {
    local u
    for u in $(db_users); do
        if acct_os_exists "$u"; then acct_kill_sessions "$u"; _hook key_forget "$u"; userdel -f "$u" 2>/dev/null; fi
        db_del "$u"
        log_event "delete-all $u"
        echo "$u"
    done
}

# Backups kept by the panel, newest first.
acct_backup_list() {
    ls -1t "$VPSP_BACKUP_DIR"/vpspanel-backup-*.tar.gz 2>/dev/null
}

# ---------------------------------------------------------------- backup ---
# acct_backup FILE - accounts.db plus password hashes, restorable on a new VPS.
acct_backup() {
    local out=$1 tmp u
    tmp=$(mktemp -d) || return 1
    db_init
    cp "$VPSP_DB" "$tmp/accounts.db"
    : > "$tmp/shadow"
    for u in $(db_users); do
        getent shadow "$u" | cut -d: -f1,2 >> "$tmp/shadow"
    done
    # Data quota and speed limit ("name:quota_bytes:speed:K", speed in KB/s;
    # backups from before 0.6.0 have no ":K" and kbit/s); older versions
    # ignore this file.
    if declare -F tc_file > /dev/null && [[ -f $(tc_file ssh) ]]; then
        awk -F: '{ print $1 ":" $2 ":" $5 ":K" }' "$(tc_file ssh)" > "$tmp/traffic"
    else
        : > "$tmp/traffic"
    fi
    # SSH public keys ("name key-line"); older versions ignore this file.
    : > "$tmp/keys"
    if declare -F key_has > /dev/null; then
        for u in $(db_users); do key_has "$u" && printf '%s %s\n' "$u" "$(head -n 1 "$KEY_DIR/$u.pub")" >> "$tmp/keys"; done
    fi
    printf 'vpspanel-backup 1\n' > "$tmp/VERSION"
    (umask 077; tar -czf "$out" -C "$tmp" VERSION accounts.db shadow traffic keys) || { rm -rf "$tmp"; return 1; }
    rm -rf "$tmp"
    log_event "backup -> $out"
}

# acct_restore FILE - recreate missing accounts from a backup. Existing users are skipped.
acct_restore() {
    local in=$1 tmp line user exp limit created kind hash restored=0 skipped=0
    [[ -f $in ]] || { err "Backup file not found: $in"; return 1; }
    tmp=$(mktemp -d) || return 1
    tar -xzf "$in" -C "$tmp" traffic 2>/dev/null || : > "$tmp/traffic"
    tar -xzf "$in" -C "$tmp" keys 2>/dev/null || : > "$tmp/keys"
    if ! tar -xzf "$in" -C "$tmp" VERSION accounts.db shadow 2>/dev/null \
       || ! grep -qx 'vpspanel-backup 1' "$tmp/VERSION"; then
        rm -rf "$tmp"; err "Not a valid vpspanel backup."; return 1
    fi
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        IFS=: read -r user exp limit created kind <<< "$line"
        if ! valid_username "$user" || ! [[ $exp =~ ^[0-9]+$ && $limit =~ ^[0-9]+$ && $created =~ ^[0-9]+$ ]]; then
            warn "Skipping malformed entry: $line"; skipped=$((skipped+1)); continue
        fi
        if acct_os_exists "$user"; then
            warn "Skipping '$user': user already exists."; skipped=$((skipped+1)); continue
        fi
        hash=$(awk -F: -v u="$user" '$1 == u { print $2 }' "$tmp/shadow")
        [[ -n $hash ]] || hash='!'
        if ! useradd -M -N -g "$VPSP_GROUP" -s "$VPSP_SHELL" -c "vpspanel" \
                -e "$(chage_date "$exp")" -p "$hash" "$user"; then
            skipped=$((skipped+1)); continue
        fi
        db_put "$user" "$exp" "$limit" "$created" "${kind:-normal}"
        if declare -F tc_restore_limits > /dev/null; then tc_restore_limits "$user" "$tmp/traffic"; fi
        line=$(awk -v u="$user" '$1 == u { sub(/^[^ ]+ /, ""); print; exit }' "$tmp/keys")
        if [[ -n $line ]] && declare -F key_set > /dev/null; then key_set "$user" "$line" > /dev/null || warn "The SSH key of '$user' was not restored."; fi
        restored=$((restored+1))
    done < "$tmp/accounts.db"
    rm -rf "$tmp"
    log_event "restore <- $in restored=$restored skipped=$skipped"
    ok "Restored $restored account(s), skipped $skipped."
}
