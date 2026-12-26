# shellcheck shell=bash
# vpspanel - shared helpers: paths, config, UI, logging, validation.
# This file is sourced by the panel commands; it is never executed directly.

VPSP_VERSION="0.6.0"

# All paths can be overridden from the environment (used by the test suite).
VPSP_HOME="${VPSP_HOME:-/opt/vpspanel}"
VPSP_ETC="${VPSP_ETC:-/etc/vpspanel}"
VPSP_DB="${VPSP_DB:-$VPSP_ETC/accounts.db}"
VPSP_CONF="${VPSP_CONF:-$VPSP_ETC/panel.conf}"
VPSP_LOG="${VPSP_LOG:-/var/log/vpspanel.log}"
VPSP_GROUP="${VPSP_GROUP:-vpsusers}"
VPSP_SHELL="${VPSP_SHELL:-/bin/false}"
VPSP_BACKUP_DIR="${VPSP_BACKUP_DIR:-/root/vpspanel-backups}"
VPSP_SVC_USER="${VPSP_SVC_USER:-vpspanel-svc}"   # unprivileged user for Xray/Hysteria2

# ---------------------------------------------------------------- config ---
# Defaults; panel.conf (KEY=value lines) overrides them.
DEFAULT_LIMIT=1          # max simultaneous logins for new accounts (0 = unlimited)
DEFAULT_DAYS=30          # default validity for new accounts
AUTO_DELETE_DAYS=0       # delete accounts N days after expiry (0 = never)
BANNER_TEXT=""           # SSH login banner shown to clients
LIMIT_EXPIRED=1          # guard closes sessions of expired accounts (1/0)
LIMIT_LOGINS=1           # guard enforces simultaneous-login limits (1/0)
PANEL_NAME="VPSPanel"    # name shown at the top of the main menu
DASH_COUNTERS=1          # main-menu header blocks (Script settings)
DASH_SYSINFO=1
DASH_DISKCPU=1
DASH_RAM=1
DASH_SWAP=0
GEN_PASS_ON=0            # general password: new users get GEN_PASS
GEN_PASS=""
SHOW_LIST_NEW=1          # show the user table in each account action
SHOW_LIST_DEL=1
SHOW_LIST_RENEW=1
SHOW_LIST_EDIT=1
SHOW_LIST_LOCK=1
SELECT_BY_NAME=0         # pick users by name instead of number
SHOW_TEMP=0              # show "Create temporary user"
LOCAL_TIME=1             # show dates in the server time zone (0 = UTC)
AUTO_BACKUP=0            # daily automatic account backup
TRAFFIC_ON=1             # count data used per account (iptables / Xray stats)
DEFAULT_QUOTA_GB=0       # data quota for new accounts in GB (0 = unlimited)
DEFAULT_SPEED_KBPS=      # speed limit for new accounts in KB/s (0 = unlimited)
DEFAULT_SPEED_MBPS=0     # the same in Mbit/s, as versions before 0.6.0 saved it
RESET_ON_RENEW=1         # renewing an account starts its data count again

readonly VPSP_CONF_KEYS="DEFAULT_LIMIT DEFAULT_DAYS AUTO_DELETE_DAYS BANNER_TEXT LIMIT_EXPIRED LIMIT_LOGINS PANEL_NAME DASH_COUNTERS DASH_SYSINFO DASH_DISKCPU DASH_RAM DASH_SWAP GEN_PASS_ON GEN_PASS SHOW_LIST_NEW SHOW_LIST_DEL SHOW_LIST_RENEW SHOW_LIST_EDIT SHOW_LIST_LOCK SELECT_BY_NAME SHOW_TEMP LOCAL_TIME AUTO_BACKUP TRAFFIC_ON DEFAULT_QUOTA_GB DEFAULT_SPEED_KBPS DEFAULT_SPEED_MBPS RESET_ON_RENEW"

# Parse panel.conf without executing it.
load_config() {
    [[ -r $VPSP_CONF ]] || return 0
    local key value
    while IFS='=' read -r key value; do
        [[ $key =~ ^[A-Z_]+$ ]] || continue
        [[ " $VPSP_CONF_KEYS " == *" $key "* ]] || continue
        value=${value%$'\r'}
        value=${value#\"}; value=${value%\"}
        printf -v "$key" '%s' "$value"
    done < "$VPSP_CONF"
}

# set_config KEY VALUE - update one key in panel.conf atomically.
set_config() {
    local key=$1 value=$2 tmp
    [[ " $VPSP_CONF_KEYS " == *" $key "* ]] || { err "Unknown setting: $key"; return 1; }
    [[ $value != *$'\n'* && $value != *'"'* ]] || { err "Value may not contain newlines or double quotes."; return 1; }
    mkdir -p "$(dirname "$VPSP_CONF")"
    tmp=$(mktemp "${VPSP_CONF}.XXXXXX") || return 1
    if [[ -f $VPSP_CONF ]]; then
        grep -v "^${key}=" "$VPSP_CONF" > "$tmp" || true
    fi
    printf '%s="%s"\n' "$key" "$value" >> "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$VPSP_CONF"
    printf -v "$key" '%s' "$value"
}

# -------------------------------------------------------------------- UI ---
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    C_RED=$'\e[1;31m' C_GRN=$'\e[1;32m' C_YLW=$'\e[1;33m' C_BLU=$'\e[1;34m'
    C_CYN=$'\e[1;36m' C_BLD=$'\e[1m' C_DIM=$'\e[2m' C_RST=$'\e[0m'
    C_WHT=$'\e[1;97m'     # item labels and values
    C_FRM=$'\e[0;31m'     # frame lines (red)
    C_BG_RED=$'\e[1;97;41m' C_BG_GRY=$'\e[1;97;100m' C_BG_BLU=$'\e[1;97;44m'
else
    C_RED='' C_GRN='' C_YLW='' C_BLU='' C_CYN='' C_BLD='' C_DIM='' C_RST=''
    C_WHT='' C_FRM='' C_BG_RED='' C_BG_GRY='' C_BG_BLU=''
fi

info() { printf '%s\n' "${C_CYN}[i]${C_RST} $*"; }
ok()   { printf '%s\n' "${C_GRN}[+]${C_RST} $*"; }
warn() { printf '%s\n' "${C_YLW}[!]${C_RST} $*" >&2; }
err()  { printf '%s\n' "${C_RED}[x]${C_RST} $*" >&2; }
die()  { err "$*"; exit 1; }

# Screens are 60 columns wide (down to 40 on narrow terminals). Frames use
# box-drawing characters.
UI_W=60 UI_RULE="" UI_SEP="" UI_THIN="" UI_ARROW=">"
ui_refresh_width() {
    local c=${COLUMNS:-} ch='=' th='-' i
    [[ -n $c ]] || c=$(tput cols 2>/dev/null) || c=60
    [[ $c =~ ^[0-9]+$ ]] || c=60
    (( c > 60 )) && c=60
    (( c < 40 )) && c=40
    UI_W=$c
    # Like ADMRufu, always draw box characters; VPSP_ASCII=1 falls back to plain ASCII.
    [[ ${VPSP_ASCII:-0} == 1 ]] || { ch='═'; th='─'; }
    UI_RULE="" UI_SEP="" UI_THIN=""
    for (( i = 0; i < UI_W; i++ )); do UI_RULE+=$ch; UI_SEP+='-'; UI_THIN+=$th; done
}
ui_refresh_width

ui_line() { printf '%s\n' "${C_FRM}${UI_RULE}${C_RST}"; }   # ═══ frame line
ui_sep()  { printf '%s\n' "${C_FRM}${UI_SEP}${C_RST}"; }    # --- group separator
ui_thin() { printf '%s\n' "${C_FRM}${UI_THIN}${C_RST}"; }   # ─── under status lines
# ui_center TEXT [COLOR] - centre plain TEXT in the screen width.
ui_center() {
    local pad=$(( (UI_W - ${#1}) / 2 ))
    (( pad < 0 )) && pad=0
    printf '%*s%s\n' "$pad" '' "${2:-}$1${2:+$C_RST}"
}
ui_title() { ui_line; ui_center "$*" "$C_WHT"; ui_line; }
# ui_item N LABEL - "  [1]> LABEL"; two-digit numbers start one column left.
ui_item() {
    local pad='  '
    (( ${#1} > 1 )) && pad=' '
    printf '%s%s%s%s>%s %s%s%s\n' "$pad" "$C_GRN" "[$1]" "$C_RED" "$C_RST" "$C_WHT" "$2" "$C_RST"
}
# ui_kv LABEL VALUE - aligned status line.
ui_kv()    { printf ' %s%-15s%s %s\n' "$C_GRN" "$1" "$C_RST" "$2"; }
ui_pause() {
    [[ -t 0 ]] || return 0
    ui_line
    ui_center ">> Press Enter to continue <<" "$C_YLW"
    read -r _ || true
}
# ui_step TEXT STATUS - "           systemctl restart x..........OK"
ui_step() {
    local text=${1:0:36} st=$2 col=$C_GRN n
    [[ $st == OK ]] || col=$C_RED
    n=$(( 38 - ${#text} )); (( n < 1 )) && n=1
    printf '           %s%s%s%s%s\n' "$C_WHT" "$text" "$(printf '%*s' "$n" '' | tr ' ' '.')" "$col$st" "$C_RST"
}
# run_step TEXT CMD... - run CMD quietly and report it with ui_step.
run_step() {
    local text=$1; shift
    if "$@" > /dev/null 2>&1; then ui_step "$text" OK; return 0; fi
    ui_step "$text" Failed; return 1
}

# ask VAR "Prompt" [default] - read a line into VAR.
ask() {
    local __var=$1 __prompt=$2 __def=${3:-} __ans
    if [[ -n $__def ]]; then
        read -r -p "  $__prompt [$__def]: " __ans || return 1
        __ans=${__ans:-$__def}
    else
        read -r -p "  $__prompt: " __ans || return 1
    fi
    printf -v "$__var" '%s' "$__ans"
}

# ask_secret VAR "Prompt" - read without echo.
ask_secret() {
    local __var=$1 __ans
    read -r -s -p "  $2: " __ans || return 1
    printf '\n'
    printf -v "$__var" '%s' "$__ans"
}

# confirm "Question" - returns 0 on yes.
confirm() {
    local ans
    read -r -p "  $1 [y/N]: " ans || return 1
    [[ $ans =~ ^[Yy]([Ee][Ss])?$ ]]
}

# --------------------------------------------------------------- logging ---
log_event() {
    { printf '%s  %s\n' "$(date '+%F %T')" "$*" >> "$VPSP_LOG"; } 2>/dev/null || true
}

# ------------------------------------------------------------ validation ---
# Usernames: lowercase letter or underscore first, 2-32 chars total.
valid_username() { [[ $1 =~ ^[a-z_][a-z0-9_-]{1,31}$ ]]; }

# Passwords: 3-64 printable characters, no whitespace or colons.
valid_password() {
    local p=$1
    (( ${#p} >= 3 && ${#p} <= 64 )) || return 1
    [[ $p =~ ^[[:graph:]]+$ ]] || return 1
    [[ $p != *:* ]]
}

# valid_int VALUE MIN MAX
valid_int() {
    [[ $1 =~ ^[0-9]+$ ]] || return 1
    (( 10#$1 >= $2 && 10#$1 <= $3 ))
}

valid_port() { valid_int "$1" 1 65535; }

# Hostnames / domains: labels of letters, digits and hyphens.
valid_domain() { [[ $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }

require_root() {
    [[ $(id -u) -eq 0 ]] || die "This command must be run as root."
}

has_cmd() { command -v "$1" > /dev/null 2>&1; }

# gh_latest_tag OWNER/REPO - tag of the latest GitHub release. Follows the
# /releases/latest redirect first (no API rate limit), then tries the API.
gh_latest_tag() {
    local url tag
    url=$(curl -fsSIL --retry 3 --retry-delay 2 -o /dev/null -w '%{url_effective}' \
          "https://github.com/$1/releases/latest" 2>/dev/null)
    tag=${url##*/releases/tag/}
    tag=${tag//%2F//}
    if [[ -z $url || $tag == "$url" || -z $tag ]]; then
        tag=$(curl -fsSL --retry 3 --retry-delay 2 "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
              | jq -r '.tag_name // empty' 2>/dev/null)
    fi
    [[ -n $tag ]] && printf '%s\n' "$tag"
}

# The system user that runs proxy services, and a settings folder it can
# traverse (mode 711: no listing; each file keeps its own permissions).
svc_user_ensure() {
    getent passwd "$VPSP_SVC_USER" > /dev/null \
        || useradd --system --user-group --no-create-home --home-dir /nonexistent \
                   --shell /usr/sbin/nologin "$VPSP_SVC_USER" \
        || { err "Could not create the $VPSP_SVC_USER system user."; return 1; }
    mkdir -p "$VPSP_ETC" && chmod 711 "$VPSP_ETC"
}

# apt_install PKG... - install Debian packages quietly, only those missing.
apt_install() {
    local p missing=()
    for p in "$@"; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed' || missing+=("$p")
    done
    (( ${#missing[@]} )) || return 0
    info "Installing: ${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${missing[@]}" > /dev/null 2>&1 && return 0
    # The package lists may be stale on a fresh VPS; refresh once and retry.
    apt-get update -q > /dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${missing[@]}" > /dev/null 2>&1 \
        || { err "apt-get install ${missing[*]} failed."; return 1; }
}

# ------------------------------------------------------------------ time ---
# VPSP_NOW lets tests pin the clock.
now_epoch() { if [[ -n ${VPSP_NOW:-} ]]; then printf '%s\n' "$VPSP_NOW"; else date +%s; fi; }

# Expiry for an account valid N days: the end (23:59:59) of the Nth day from today.
expiry_from_days() {
    local base=${2:-$(now_epoch)}
    date -d "$(date -d "@$base" +%F) + $1 days 23:59:59" +%s
}

expiry_from_hours() { printf '%s\n' $(( $(now_epoch) + $1 * 3600 )); }
expiry_from_minutes() { printf '%s\n' $(( $(now_epoch) + $1 * 60 )); }

fmt_date() { if [[ ${LOCAL_TIME:-1} == 1 ]]; then date -d "@$1" "+%Y-%m-%d %H:%M"; else TZ=UTC date -d "@$1" "+%Y-%m-%d %H:%M UTC"; fi; }

# Whole days remaining (rounded up), 0 when expired.
days_left() {
    local diff=$(( $1 - $(now_epoch) ))
    (( diff <= 0 )) && { echo 0; return; }
    echo $(( (diff + 86399) / 86400 ))
}

# fmt_bytes N - "1.23 GB" (binary units, as phone apps show them).
fmt_bytes() {
    awk -v b="${1:-0}" 'BEGIN { split("B KB MB GB TB", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%d B", b; else printf "%.2f %s", b, u[i] }'
}

# gb_to_bytes "1.5" - bytes as an integer; fails unless 0-1048576 GB.
gb_to_bytes() {
    [[ $1 =~ ^[0-9]{1,7}(\.[0-9]{1,3})?$ ]] || return 1
    awk -v g="$1" 'BEGIN { if (g > 1048576) exit 1; printf "%.0f\n", g * 1073741824 }'
}
bytes_to_gb() { awk -v b="${1:-0}" 'BEGIN { s = sprintf("%.3f", b / 1073741824); sub(/\.?0+$/, "", s); print s }'; }

# Speed limits are in KB/s (1 KB = 1024 bytes, as fmt_bytes and the kernel's
# hashlimit count), the unit phone speed meters show. 0 = unlimited.
SPEED_MIN=8 SPEED_MAX=1000000
# speed_value "512" - the number, or fail unless 0 or SPEED_MIN-SPEED_MAX.
speed_value() {
    [[ $1 =~ ^[0-9]{1,7}$ ]] || return 1
    local k=$((10#$1))
    (( k == 0 || (k >= SPEED_MIN && k <= SPEED_MAX) )) || return 1
    echo "$k"
}
# kbit_to_kbs 2000 - a speed saved in kbit/s (before 0.6.0) in KB/s, the
# same rate the kernel was given for it.
kbit_to_kbs() { awk -v k="${1:-0}" 'BEGIN { s = int(k * 125 / 1024); if (k > 0 && s < 1) s = 1; print s }'; }
# Speed limit for new accounts (KB/s), also from the old Mbit/s setting.
default_speed() {
    if [[ -n ${DEFAULT_SPEED_KBPS:-} ]]; then speed_value "$DEFAULT_SPEED_KBPS" || echo 0
    else kbit_to_kbs "$(awk -v m="${DEFAULT_SPEED_MBPS:-0}" 'BEGIN { printf "%d", m * 1000 }')"; fi
}
fmt_speed() { if (( ${1:-0} == 0 )); then printf 'unlimited'; else printf '%s KB/s' "$1"; fi; }

# Date given to `chage -E`: the day after expiry, so the OS never locks an
# account earlier than the panel does. The guard service enforces the exact time.
chage_date() { date -d "@$(( $1 + 86400 ))" +%F; }
