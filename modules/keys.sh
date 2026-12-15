# shellcheck shell=bash
# vpspanel module: optional SSH key login for panel accounts (OpenSSH and
# Dropbear). The password keeps working; a key is an extra way in.
#
# The account's public key is kept in $KEY_DIR/USER.pub. While the account may
# log in (not locked, not expired) it is written to ~USER/.ssh/authorized_keys,
# which OpenSSH and Dropbear both read. That file and its folders belong to
# root, so the account cannot change them. A lock (by the admin or a data
# quota) or the expiry empties the file at once: with PAM, OpenSSH does not
# refuse key logins of a password-locked account by itself.
#
# A private key generated here is kept for the admin in $KEY_OUT/USER.key
# (root only), so it can be shown again, until the key is removed.

KEY_DIR=$VPSP_ETC/keys
KEY_OUT=/root/vpspanel-keys

key_has()  { [[ -s $KEY_DIR/$1.pub ]]; }
key_home() { getent passwd "$1" | cut -d: -f6; }

# The account may log in now: it exists, is not locked and has not expired.
key_active() {
    acct_os_exists "$1" || return 1
    acct_is_locked "$1" && return 1
    acct_is_panel "$1" && acct_is_expired "$1" && return 1
    return 0
}

# "RSA 3072 SHA256:..." for a public key file.
key_describe() {
    local l
    l=$(ssh-keygen -l -f "$1" 2>/dev/null) || return 1
    # "3072 SHA256:xxx comment (RSA)"
    awk '{ t = $NF; gsub(/[()]/, "", t); print t, $1, $2 }' <<< "$l"
}

# key_sync USER - authorized_keys holds the key exactly while the account may
# log in; nothing is touched for accounts without a panel key.
key_sync() {
    local u=$1 home f want=''
    home=$(key_home "$u")
    [[ $home == /* && $home != / ]] || return 0
    f=$home/.ssh/authorized_keys
    if key_has "$u" && key_active "$u"; then want=$(cat "$KEY_DIR/$u.pub"); fi
    if [[ -z $want ]]; then
        # Disabled (or no key): leave an empty file behind, never the key.
        if key_has "$u" && [[ -s $f ]]; then : > "$f"; fi
        return 0
    fi
    if [[ ! -d $home ]]; then
        [[ $home == "/home/$u" ]] || { err "The home folder of '$u' ($home) does not exist."; return 1; }
        install -d -m 755 -o root -g root "$home" || return 1
    fi
    install -d -m 755 -o root -g root "$home/.ssh" || return 1
    if [[ $(cat "$f" 2>/dev/null) != "$want" ]]; then
        printf '%s\n' "$want" > "$f.tmp" && chown root:root "$f.tmp" && chmod 644 "$f.tmp" && mv -f "$f.tmp" "$f" || return 1
    fi
    return 0
}

# Every minute (guard): keys follow locks and expiry; keys of accounts that
# no longer exist are removed.
key_sync_all() {
    local f u
    [[ -d $KEY_DIR ]] || return 0
    for f in "$KEY_DIR"/*.pub; do
        [[ -e $f ]] || continue
        u=${f##*/}; u=${u%.pub}
        if acct_is_panel "$u" && acct_os_exists "$u"; then key_sync "$u"; else key_forget "$u"; fi
    done
    return 0
}

# key_forget USER - remove the key and what the panel created for it.
key_forget() {
    local u=$1 home
    [[ -e $KEY_DIR/$u.pub || -e $KEY_OUT/$u.key ]] || return 0
    home=$(key_home "$u")
    [[ -n $home ]] || home=/home/$u
    rm -f "$KEY_DIR/$u.pub" "$KEY_OUT/$u.key"
    if [[ $home == /* && $home != / && -d $home/.ssh ]]; then
        rm -f "$home/.ssh/authorized_keys"
        # Folders the panel made (root's, now empty) go too.
        [[ $(stat -c %U "$home/.ssh") == root ]] && rmdir "$home/.ssh" 2>/dev/null
        [[ $home == "/home/$u" && $(stat -c %U "$home") == root ]] && rmdir "$home" 2>/dev/null
    fi
    return 0
}

_key_need() {
    acct_is_panel "$1" && acct_os_exists "$1" || { err "No account '$1'."; return 1; }
    has_cmd ssh-keygen || apt_install openssh-client || return 1
    mkdir -p "$KEY_DIR" && chmod 700 "$KEY_DIR"
}

# key_new USER [rsa|ed25519] - new key pair; the public key goes to the
# account, the private key to $KEY_OUT/USER.key. Prints that path.
key_new() {
    local u=$1 type=${2:-rsa} tmp
    _key_need "$u" || return 1
    tmp=$(mktemp -d) || return 1
    case $type in
        # PEM ("BEGIN RSA PRIVATE KEY") is read by the most apps and libraries.
        rsa)     ssh-keygen -q -t rsa -b 3072 -m PEM -N '' -C "$u@vpspanel" -f "$tmp/k" < /dev/null ;;
        ed25519) ssh-keygen -q -t ed25519 -N '' -C "$u@vpspanel" -f "$tmp/k" < /dev/null ;;
        *)       rm -rf "$tmp"; err "Key type must be rsa or ed25519."; return 1 ;;
    esac || { rm -rf "$tmp"; err "ssh-keygen failed."; return 1; }
    mkdir -p "$KEY_OUT" && chmod 700 "$KEY_OUT"
    install -m 600 "$tmp/k.pub" "$KEY_DIR/$u.pub" && install -m 600 "$tmp/k" "$KEY_OUT/$u.key" \
        || { rm -rf "$tmp"; return 1; }
    rm -rf "$tmp"
    key_sync "$u" || return 1
    log_event "key: new $type key for $u ($(key_describe "$KEY_DIR/$u.pub" | cut -d' ' -f3))"
    printf '%s\n' "$KEY_OUT/$u.key"
}

# key_set USER "PUBLIC KEY" - use the user's own key (one line, as in
# authorized_keys, without options).
key_set() {
    local u=$1 key=$2 tmp
    _key_need "$u" || return 1
    key=$(printf '%s' "$key" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [[ $key != *$'\n'* && $key =~ ^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] \
        || { err "That is not an SSH public key (it starts with ssh-rsa, ssh-ed25519 or ecdsa-sha2-...)."; return 1; }
    tmp=$(mktemp) || return 1
    printf '%s\n' "$key" > "$tmp"
    if ! ssh-keygen -l -f "$tmp" > /dev/null 2>&1; then rm -f "$tmp"; err "The public key is damaged."; return 1; fi
    install -m 600 "$tmp" "$KEY_DIR/$u.pub"; rm -f "$tmp"
    rm -f "$KEY_OUT/$u.key"    # a saved private key no longer matches
    key_sync "$u" || return 1
    log_event "key: own public key for $u ($(key_describe "$KEY_DIR/$u.pub" | cut -d' ' -f3))"
}

key_remove() {
    acct_is_panel "$1" || { err "No account '$1'."; return 1; }
    key_has "$1" || { err "'$1' has no SSH key."; return 1; }
    key_forget "$1"
    log_event "key: removed for $1"
}

# key_status USER - "RSA 3072 SHA256:... (active)" or "none".
key_status() {
    key_has "$1" || { echo none; return 0; }
    printf '%s (%s)\n' "$(key_describe "$KEY_DIR/$1.pub" || echo unreadable)" \
        "$(key_active "$1" && echo active || echo 'disabled while locked or expired')"
}

# Accounts with a key: "user type bits fingerprint state private-key-saved".
key_list() {
    local f u
    for f in "$KEY_DIR"/*.pub; do
        [[ -e $f ]] || continue
        u=${f##*/}; u=${u%.pub}
        acct_is_panel "$u" || continue
        printf '%s %s %s %s\n' "$u" "$(key_describe "$f" || echo '? ? ?')" \
            "$(key_active "$u" && echo active || echo disabled)" "$([[ -f $KEY_OUT/$u.key ]] && echo yes || echo no)"
    done
}

# ------------------------------------------------------------------- menu ---
key_menu_info() {
    ui_kv "Accounts with a key:" "$(key_list | grep -c .)"
    ui_kv "Login:" "password, or the key (optional)"
}

_key_show_private() {
    local u=$1
    ui_line
    ui_center "PRIVATE KEY OF $u" "$C_YLW"
    ui_line
    cat "$KEY_OUT/$u.key"
    ui_line
    ui_kv "Saved in:" "$KEY_OUT/$u.key"
    ui_kv "Key:" "$(key_status "$u")"
    info "Give this private key to the user (as a file or pasted into the app's"
    info "private-key field). The user name stays '$u'; the password still works too."
}

m_key_new() {
    local u t
    clear 2>/dev/null; ui_title "CREATE AN SSH KEY"
    pick_account u "$SHOW_LIST_EDIT" || return 0
    if key_has "$u"; then confirm "'$u' already has a key. Replace it (the old key stops working)?" || return 0; fi
    ui_sep
    printf '  %s[1]%s RSA 3072  - works in most SSH and tunnel apps\n' "$C_GRN" "$C_RST"
    printf '  %s[2]%s Ed25519   - shorter, for newer apps\n' "$C_GRN" "$C_RST"
    ask t "Key type" 1 || return 0
    case $t in 1) t=rsa ;; 2) t=ed25519 ;; *) err "Choose 1 or 2."; return 1 ;; esac
    key_new "$u" "$t" > /dev/null || return 1
    clear 2>/dev/null
    _key_show_private "$u"
}

m_key_set() {
    local u k
    clear 2>/dev/null; ui_title "USE THE USER'S OWN PUBLIC KEY"
    pick_account u "$SHOW_LIST_EDIT" || return 0
    info "Paste one line: ssh-rsa AAAA... or ssh-ed25519 AAAA..."
    ask k "Public key" || return 0
    [[ -n $k ]] || return 0
    key_set "$u" "$k" && ok "Key login is on for '$u': $(key_status "$u")"
}

m_key_show() {
    local u
    clear 2>/dev/null; ui_title "SHOW A PRIVATE KEY"
    pick_account u "$SHOW_LIST_EDIT" || return 0
    if ! key_has "$u"; then warn "'$u' has no SSH key."; return 0; fi
    if [[ ! -f $KEY_OUT/$u.key ]]; then
        warn "'$u' uses its own public key; the panel has no private key for it."
        return 0
    fi
    _key_show_private "$u"
}

m_key_del() {
    local u
    clear 2>/dev/null; ui_title "REMOVE AN SSH KEY"
    pick_account u "$SHOW_LIST_EDIT" || return 0
    key_has "$u" || { warn "'$u' has no SSH key."; return 0; }
    confirm "Remove the key of '$u'? Its password keeps working." && key_remove "$u" && ok "Key removed."
}

m_key_list() {
    local u t b fp st saved n=0
    printf ' %s%-18s %-8s %-9s %-11s %s%s\n' "$C_WHT" USER TYPE STATE "SAVED KEY" FINGERPRINT "$C_RST"
    ui_thin
    while read -r u t b fp st saved; do
        n=$((n + 1))
        printf ' %-18s %-8s %-9s %-11s %s\n' "$u" "$t${b:+ $b}" "$st" "$saved" "${fp:0:26}..."
    done < <(key_list)
    (( n )) || info "No account has a key yet."
}

m_key_notes() {
    info "SSH key login is optional: the account's password keeps working."
    info "One key per account. A new key replaces the old one at once."
    info "The key works on every OpenSSH and Dropbear port, and through the"
    info "WebSocket/SSL proxies in front of them. It stops working while the"
    info "account is locked (also by a data quota) or expired, like the password."
    info "RSA keys are in PEM format, which most tunnel apps accept; Ed25519 keys"
    info "are in OpenSSH format. Command line: vpspanel key USER [rsa|ed25519]."
}

key_menu() {
    while menu_show "SSH KEY LOGIN (OPTIONAL)" key_menu_info \
        "CREATE A KEY FOR A USER|m_key_new" \
        "USE THE USER'S OWN PUBLIC KEY|m_key_set" \
        "SHOW A USER'S PRIVATE KEY|m_key_show" \
        "REMOVE A USER'S KEY|m_key_del" \
        "USERS WITH A KEY|m_key_list" \
        "@NOTES|m_key_notes"
    do :; done
}
