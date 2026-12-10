#!/bin/bash
# ============================================================
#  Launcher - IT-Aman Suite
#  Developed by: Mahmoud Rabia Kassem
#  Specialist IT Admin
#  © All Rights Reserved 2026 - IT-Aman
#   Final version 
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# ── Download directory ────────────────────────────────────────
DOWN_DIR="/usr/down-aman.$$"   # one folder per launcher run (/usr is root-only)
# ── Printer Tools packages ───────────────────────────────────
# Both zips are hosted on GitHub. Whatever the source, every download is checked
# against the SIGNED release manifest before anything is unpacked or run.
MF_ZIP_URL="https://raw.githubusercontent.com/reyad-lab/Printers-Tools/main/sources/release/Printers-Tools-MF.zip"
FS_ZIP_URL="https://raw.githubusercontent.com/reyad-lab/Printers-Tools/main/sources/release/Printers-Tools-FS.zip"
# ── Google Sheets Webhook ─────────────────────────────────────
SHEETS_WEBHOOK_URL="https://script.google.com/macros/s/AKfycbzeo0cOqwf5AH-Oy3vgajHVbHd4n0qYfUnygZhe9V32xhgrC_bGu3F_z3Coz4oc3uylfw/exec"
# ── Log installation result to Google Sheets ─────────────────
log_to_sheets() {
    # Local-test mode: no data leaves the device. Production default (unset) is unchanged.
    if [[ -n "$ITAMAN_NO_TELEMETRY" ]]; then
        echo -e "${CYAN}[SHEETS]${RESET} Skipped (ITAMAN_NO_TELEMETRY is set: local test mode)."
        return 0
    fi
    local action="$1"   # e.g. "Printers-Tools MF V1.2"
    local status="$2"   # "Success" or "Failed"

    local computer_name os_info timestamp user_name
    computer_name=$(hostname)
   os_info="$(lsb_release -ds 2>/dev/null) | Kernel $(uname -r)"
    timestamp=$(date "+%Y-%m-%d %H:%M:%S")
      user_name=$(logname 2>/dev/null || echo "${SUDO_USER:-root}")

    local payload
    payload=$(printf '{"timestamp":"%s","user":"%s","os":"%s","computer_name":"%s","action":"%s","status":"%s"}' \
    "$timestamp" "$user_name" "$os_info" "$computer_name" "$action" "$status")

    echo -e "${CYAN}[SHEETS]${RESET} Sending installation log to Google Sheets..."
    curl -s -L -X POST "$SHEETS_WEBHOOK_URL" \
        -H "Content-Type: application/json" \
        -d "$payload" &>/dev/null
    local curl_code=$?

    if [[ $curl_code -eq 0 ]]; then
        echo -e "${GREEN}[SHEETS]${RESET} ✔ Log sent successfully."
    else
        echo -e "${YELLOW}[SHEETS]${RESET} ⚠ Could not send log (no internet or webhook error)."
    fi
}

# ── Pick the download URL (local test mode: ITAMAN_BASE_URL replaces GitHub) ──
# usage: itaman_url FILE_NAME DEFAULT_URL
itaman_url() {
    if [[ -n "$ITAMAN_BASE_URL" ]]; then
        echo "$ITAMAN_BASE_URL/$1"
    else
        echo "$2"
    fi
}

# ── Download one file and verify it against the signed manifest ──
# usage: download_file URL SAVE_PATH LABEL MANIFEST_KEY
download_file() {
    local URL="$1"
    local SAVE_PATH="$2"
    local LABEL="$3"
    local KEY="$4"

    if [[ -z "$URL" ]]; then
        echo -e "${RED}[DOWNLOAD]${RESET} No download URL for $LABEL"
        return 1
    fi

    echo -e "${CYAN}[DOWNLOAD]${RESET} Downloading $LABEL ..."
    curl -L --fail --retry 5 --retry-delay 3 --max-time 60 --progress-bar \
        -o "$SAVE_PATH" "$URL"

    if [[ ! -s "$SAVE_PATH" ]]; then
        echo -e "${RED}[DOWNLOAD]${RESET} $LABEL: download failed or file is empty"
        rm -f "$SAVE_PATH"
        return 1
    fi

    # Mandatory: the hash must match the SIGNED manifest.
    if [[ -z "$KEY" ]] || ! verify_sha256_or_abort "$SAVE_PATH" "$KEY"; then
        echo -e "${RED}[VERIFY]${RESET} $LABEL does not match the signed manifest, refusing it."
        rm -f "$SAVE_PATH"
        return 1
    fi

    echo -e "${GREEN}[OK]${RESET} $LABEL downloaded and verified - Size: $(du -sh "$SAVE_PATH" | cut -f1)"
    return 0
}
# >>> IT-AMAN SIGNED-RELEASE VERIFY BLOCK (v1) >>>
# Trust model: a public key pinned in /etc/it-aman (installed by the launcher)
# verifies ONE signed release manifest. Every downloaded archive/payload is
# checked against SHA256 values listed in that signed manifest. Anything that
# fails verification is refused (fail closed). Download locations are NOT
# trusted; only the signature is.
ITAMAN_ETC="/etc/it-aman"
ITAMAN_KEYRING="$ITAMAN_ETC/release-key.gpg"
ITAMAN_FPR_FILE="$ITAMAN_ETC/release-key.fpr"
ITAMAN_STATE="/var/lib/it-aman"
ITAMAN_WORK="$ITAMAN_STATE/work"
ITAMAN_DEFAULT_BASE="https://raw.githubusercontent.com/reyad-lab/Printers-Tools/main/sources/release"
# Optional: point downloads at a local test server (location only, not trust).
ITAMAN_BASE_URL="${ITAMAN_BASE_URL:-}"
ITAMAN_MANIFEST=""

itaman_log() { echo "[verify] $*" >&2; }

# Root-only folders: nobody else can swap files between check and use.
itaman_prepare_dirs() {
    local own=()
    [ "$EUID" -eq 0 ] && own=(-o root -g root)
    install -d -m 0755 "${own[@]}" "$ITAMAN_ETC" || return 1
    install -d -m 0700 "${own[@]}" "$ITAMAN_STATE" "$ITAMAN_WORK" || return 1
    # remove leftovers of finished/crashed operations (older than a day)
    find "$ITAMAN_WORK" -maxdepth 1 -type d -name 'op.*' -mmin +1440 -exec rm -rf {} + 2>/dev/null
    return 0
}

# itaman_url NAME DEFAULT_URL  -> where to download NAME from
itaman_url() {
    if [ -n "$ITAMAN_BASE_URL" ]; then echo "$ITAMAN_BASE_URL/$1"; else echo "$2"; fi
}

# Verify detached signature $2 over file $1 with the pinned key.
itaman_verify_sig() {
    local file="$1" sig="$2" want gh out good fpr
    want=$(tr -d '[:space:]' < "$ITAMAN_FPR_FILE" 2>/dev/null)
    if [ -z "$want" ] || [ ! -s "$ITAMAN_KEYRING" ]; then
        itaman_log "pinned public key is not installed in $ITAMAN_ETC (run the launcher first)"
        return 1
    fi
    command -v gpgv >/dev/null 2>&1 || { itaman_log "gpgv is not installed"; return 1; }
    gh=$(mktemp -d "$ITAMAN_WORK/gh.XXXXXX") || return 1
    out=$(gpgv --homedir "$gh" --keyring "$ITAMAN_KEYRING" --status-fd 1 "$sig" "$file" 2>/dev/null)
    rm -rf "$gh"
    if echo "$out" | grep -qE '^\[GNUPG:\] (BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG)'; then
        itaman_log "signature is bad, expired or revoked"; return 1
    fi
    echo "$out" | grep -q '^\[GNUPG:\] GOODSIG ' || { itaman_log "no good signature"; return 1; }
    fpr=$(echo "$out" | awk '/^\[GNUPG:\] VALIDSIG /{print $NF; exit}')
    if [ "$fpr" != "$want" ]; then
        itaman_log "signed by an unexpected key"; return 1
    fi
    return 0
}

# Download + verify the signed manifest once per run. Sets ITAMAN_MANIFEST.
itaman_load_manifest() {
    local d base m rel last lastsha msha
    [ -n "$ITAMAN_MANIFEST" ] && [ -s "$ITAMAN_MANIFEST" ] && return 0
    itaman_prepare_dirs || return 1
    find "$ITAMAN_WORK" -maxdepth 1 -type d -name 'mf.*' -mmin +120 -exec rm -rf {} + 2>/dev/null
    d=$(mktemp -d "$ITAMAN_WORK/mf.XXXXXX") || return 1
    base="${ITAMAN_BASE_URL:-$ITAMAN_DEFAULT_BASE}"
    m="$d/release-manifest.txt"
    if ! curl -fsSL --connect-timeout 10 --max-time 30 "$base/release-manifest.txt" -o "$m" 2>/dev/null \
       || ! curl -fsSL --connect-timeout 10 --max-time 30 "$base/release-manifest.txt.sig" -o "$m.sig" 2>/dev/null; then
        itaman_log "could not download the signed manifest"; rm -rf "$d"; return 1
    fi
    if ! itaman_verify_sig "$m" "$m.sig"; then rm -rf "$d"; return 1; fi
    if [ "$(head -n1 "$m")" != "IT-AMAN-RELEASE-MANIFEST 1" ]; then
        itaman_log "unknown manifest format"; rm -rf "$d"; return 1
    fi
    rel=$(awk '$1=="release"{print $2; exit}' "$m")
    case "$rel" in ''|*[!0-9]*) itaman_log "manifest has no valid release number"; rm -rf "$d"; return 1 ;; esac
    msha=$(sha256sum "$m" | awk '{print $1}')
    last=0; lastsha=""
    { read -r last lastsha < "$ITAMAN_STATE/last_release"; } 2>/dev/null
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ "$rel" -lt "$last" ]; then
        itaman_log "manifest release $rel is older than the newest one seen ($last): refusing (replay)"
        rm -rf "$d"; return 1
    fi
    if [ "$rel" -eq "$last" ] && [ -n "$lastsha" ] && [ "$lastsha" != "$msha" ]; then
        itaman_log "release $rel was already seen with different content: refusing"
        rm -rf "$d"; return 1
    fi
    if [ "$rel" -gt "$last" ] || [ -z "$lastsha" ]; then
        echo "$rel $msha" > "$ITAMAN_STATE/last_release"
    fi
    ITAMAN_MANIFEST="$m"
    return 0
}

# Signed version of a product (MF or FS) from the verified manifest.
itaman_signed_version() {
    itaman_load_manifest || return 1
    awk -v p="$1" '$1=="version" && $2==p {print $3; exit}' "$ITAMAN_MANIFEST"
}

# True only if $1 is strictly newer than $2.
itaman_version_gt() {
    [ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ] && \
    [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

# The downloaded script must itself declare the signed version.
itaman_check_script_version() {
    local f="$1" want="$2" have
    have=$(grep -m1 '^CURRENT_VERSION=' "$f" | cut -d'"' -f2)
    if [ -z "$want" ] || [ "$have" != "$want" ]; then
        itaman_log "script version '$have' does not match signed version '$want'"; return 1
    fi
    return 0
}

# Used by setup.sh before it installs a script: the script must declare the signed
# version, and must not be OLDER than the same product already installed
# (equal = reinstall is fine; to go back, publish the old code as a new higher version).
# itaman_setup_precheck PRODUCT NEWFILE INSTALLED_FILE
itaman_setup_precheck() {
    local prod="$1" new="$2" inst="$3" want iprod ivers
    want=$(itaman_signed_version "$prod") || return 1
    itaman_check_script_version "$new" "$want" || return 1
    if [ -f "$inst" ]; then
        iprod=$(grep -m1 '^ITAMAN_PRODUCT=' "$inst" | cut -d'"' -f2)
        ivers=$(grep -m1 '^CURRENT_VERSION=' "$inst" | cut -d'"' -f2)
        if [ "$iprod" = "$prod" ] && [ -n "$ivers" ] && itaman_version_gt "$ivers" "$want"; then
            itaman_log "installed $prod $ivers is newer than signed $want: refusing downgrade"
            return 1
        fi
    fi
    return 0
}

# Same name and call shape as the original function. File must be in a
# root-only folder; hash comes from the SIGNED manifest.
verify_sha256_or_abort() {
    local FILE_PATH="$1" KEY="$2" expected actual
    if [ ! -f "$FILE_PATH" ]; then itaman_log "file not found: $FILE_PATH"; return 1; fi
    itaman_load_manifest || return 1
    expected=$(awk -v k="$KEY" '$1=="file" && $3==k {print $2; exit}' "$ITAMAN_MANIFEST")
    if ! printf '%s' "$expected" | grep -qE '^[0-9a-f]{64}$'; then
        itaman_log "no valid signed entry for $KEY"; return 1
    fi
    actual=$(sha256sum "$FILE_PATH" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
        itaman_log "verification FAILED for $KEY (hash differs from signed manifest)"
        return 1
    fi
    return 0
}
# <<< IT-AMAN SIGNED-RELEASE VERIFY BLOCK <<<

# >>> IT-AMAN LAUNCHER KEY BOOTSTRAP >>>
# Filled in by build-release.sh. While these still hold the placeholder text
# this launcher is an UNFINISHED package and refuses to run.
ITAMAN_EMBEDDED_FPR="683D1B94A75CC826B534D842514980CB25BF59C3"
ITAMAN_EMBEDDED_PUBKEY='-----BEGIN PGP PUBLIC KEY BLOCK-----

mDMEawbhURYJKwYBBAHaRw8BAQdASoUAtXih5hiEmG8dUgXZFU+Hl7Asm3wRoyYW
86jNEpi0PklULUFtYW4gUkVMRUFTRSBrZXkgMjAyNjExMjUgPGl0LWFtYW4tcmVs
ZWFzZUBpbnZhbGlkLmV4YW1wbGU+iJMEExYKADsWIQRoPRuUp1zIJrU02EJRSYDL
Jb9ZwwUCawbhUQIbAwULCQgHAgIiAgYVCgkICwIEFgIDAQIeBwIXgAAKCRBRSYDL
Jb9Zw/rVAP0UZ1XhOOfNzLr1MeGAc1wdVOgvtQJp/OJRDy1ejYZW6QEAxwtKCJEC
1ODCZOqGYiUHC0toAlwKU/c8wHbiuupmhgM=
=DaBW
-----END PGP PUBLIC KEY BLOCK-----'

itaman_fail() {
    zenity --error --title="IT-Aman - Verification" --text="$1" --width=460 2>/dev/null
    echo -e "${RED}[ERROR]${RESET} $1"
    exit 1
}

check_verifier() {
    if ! command -v gpgv >/dev/null 2>&1 || ! command -v gpg >/dev/null 2>&1; then
        echo -e "${YELLOW}[INFO]${RESET} Installing gnupg/gpgv (from the device's configured apt repositories)..."
        apt-get install -y gnupg gpgv 2>/dev/null
    fi
    command -v gpgv >/dev/null 2>&1 && command -v gpg >/dev/null 2>&1 || \
        itaman_fail "gpg/gpgv is missing and could not be installed.\nNothing was run."
}

# Install the pinned public key (mandatory), then verify the signed manifest.
itaman_bootstrap() {
    local tmp fpr cur own=()
    [ "$EUID" -eq 0 ] && own=(-o root -g root)
    if [ "$ITAMAN_EMBEDDED_FPR" = "__ITAMAN_FPR_PLACEHOLDER__" ]; then
        itaman_fail "This launcher has no public key built in (unfinished test package).\nNothing was run."
    fi
    itaman_prepare_dirs || itaman_fail "Cannot create $ITAMAN_ETC.\nNothing was run."
    tmp=$(mktemp -d "$ITAMAN_WORK/key.XXXXXX") || itaman_fail "Cannot create a work folder."
    printf '%s\n' "$ITAMAN_EMBEDDED_PUBKEY" > "$tmp/key.asc"
    fpr=$(GNUPGHOME="$tmp" gpg --batch --with-colons --import-options show-only --import "$tmp/key.asc" 2>/dev/null \
          | awk -F: '/^fpr:/{print $10; exit}')
    if [ -z "$fpr" ] || [ "$fpr" != "$ITAMAN_EMBEDDED_FPR" ]; then
        rm -rf "$tmp"; itaman_fail "Built-in public key does not match its fingerprint.\nNothing was run."
    fi
    cur=$(tr -d '[:space:]' < "$ITAMAN_FPR_FILE" 2>/dev/null)
    if [ -n "$cur" ] && [ "$cur" != "$fpr" ]; then
        rm -rf "$tmp"
        itaman_fail "A DIFFERENT release key is already installed on this device.\nKey replacement is not automatic. Nothing was run."
    fi
    if [ -z "$cur" ]; then
        GNUPGHOME="$tmp" gpg --dearmor < "$tmp/key.asc" > "$tmp/key.gpg" 2>/dev/null
        [ -s "$tmp/key.gpg" ] || { rm -rf "$tmp"; itaman_fail "Could not prepare the public key."; }
        install -m 0644 "${own[@]}" "$tmp/key.gpg" "$ITAMAN_KEYRING" && \
        printf '%s\n' "$fpr" > "$tmp/key.fpr" && \
        install -m 0644 "${own[@]}" "$tmp/key.fpr" "$ITAMAN_FPR_FILE" || { rm -rf "$tmp"; itaman_fail "Could not install the public key."; }
        echo -e "${GREEN}[OK]${RESET} Release key installed: $fpr"
    fi
    rm -rf "$tmp"
    itaman_load_manifest || itaman_fail "The signed release manifest could not be verified.\nNothing was run."
    echo -e "${GREEN}[OK]${RESET} Signed manifest verified."
}
# <<< IT-AMAN LAUNCHER KEY BOOTSTRAP <<<

# ── Check zenity ─────────────────────────────────────────────
check_zenity() {
    if ! command -v zenity &>/dev/null; then
        echo -e "${YELLOW}[INFO]${RESET} Installing zenity..."
        apt-get install -y zenity 2>/dev/null || { echo -e "${RED}[ERROR]${RESET} Cannot install zenity."; exit 1; }
    fi
}

# ── Check unzip ──────────────────────────────────────────────
check_unzip() {
    if ! command -v unzip &>/dev/null; then
        echo -e "${YELLOW}[INFO]${RESET} Installing unzip..."
        apt-get install -y unzip 2>/dev/null || { echo -e "${RED}[ERROR]${RESET} Cannot install unzip."; exit 1; }
    fi
}

# ── Check wget ───────────────────────────────────────────────
check_wget() {
    if ! command -v wget &>/dev/null; then
        echo -e "${YELLOW}[INFO]${RESET} Installing wget..."
        apt-get install -y wget 2>/dev/null || { echo -e "${RED}[ERROR]${RESET} Cannot install wget."; exit 1; }
    fi
}

# ── Check root ───────────────────────────────────────────────
check_root() {
    if [[ "$EUID" -ne 0 ]]; then
        zenity --error \
            --title="Permission Denied" \
            --text="Root privileges required.\n\nRun: sudo bash launcher.sh" \
            2>/dev/null
        echo -e "${RED}[ERROR]${RESET} Must run as root (sudo)."
        exit 1
    fi
}

# ── Prepare download directory ────────────────────────────────
prepare_down_dir() {
    if [[ ! -d "$DOWN_DIR" ]]; then
        mkdir -p "$DOWN_DIR"
        echo -e "${GREEN}[OK]${RESET} Created download directory: ${DOWN_DIR}"
    else
        echo -e "${CYAN}[INFO]${RESET} Download directory exists: ${DOWN_DIR}"
    fi
}

# ── Cleanup download directory on exit ───────────────────────
cleanup_down_dir() {
    if [[ -d "$DOWN_DIR" ]]; then
        rm -rf "$DOWN_DIR"
        echo -e "${GREEN}[OK]${RESET} Cleaned up: ${DOWN_DIR}"
    fi
}

# ── Welcome screen ───────────────────────────────────────────
show_welcome() {
    zenity --info \
        --title="IT-Aman — Installation Suite" \
        --text="\n<b><big>   IT-Aman — Installation Suite   </big></b>\n\n\
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n\
  <b>Made By:</b>  IT Aman Helpdesk Support Team\n\
  <b>Department:</b>      Information Technology\n\
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n\n\
This Script helps you to Install\n\
<b>Printers-Tools</b>.\n\n\
<i>© All Rights Reserved 2026 - IT-Aman</i>\n" \
        --width=500 \
        --height=380 \
        --ok-label="Continue ▶" \
        2>/dev/null
    [[ $? -ne 0 ]] && { echo -e "${YELLOW}[INFO]${RESET} Cancelled by user."; exit 0; }
}

# ── Install Printer Tools (MF or FS) ────────────────────────
install_printers() {

    local printer_choice
    printer_choice=$(zenity --list \
        --title="Printers Tools — Select Type" \
        --text="<b>Select the Printer Type to Install:</b>" \
        --radiolist \
        --column="" --column="Option" --column="Description" \
        TRUE  "MF" "Printers-Tools MF V$(itaman_signed_version MF)" \
        FALSE "FS" "Printers-Tools FS V$(itaman_signed_version FS)" \
        --width=520 --height=280 \
        2>/dev/null)

    [[ $? -ne 0 || -z "$printer_choice" ]] && {
        echo -e "${YELLOW}[INFO]${RESET} Printer Tools install cancelled."
        return 0
    }

    local zip_url zip_label zip_key

    case "$printer_choice" in
        MF)
            zip_url="$(itaman_url "Printers-Tools-MF.zip" "$MF_ZIP_URL")"
            zip_label="Printers-Tools MF V$(itaman_signed_version MF)"
            zip_key="MF_ZIP"
            ;;
        FS)
            zip_url="$(itaman_url "Printers-Tools-FS.zip" "$FS_ZIP_URL")"
            zip_label="Printers-Tools FS V$(itaman_signed_version FS)"
            zip_key="FS_ZIP"
            ;;
        *)
            echo -e "${RED}[ERROR]${RESET} Unknown selection: ${printer_choice}"
            return 1
            ;;
    esac

    echo -e "\n${CYAN}${BOLD}[PRINTERS]${RESET} Starting ${zip_label} installation..."
    echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"

    local zip_file="${DOWN_DIR}/${zip_label}.zip"
    local extract_dir="${DOWN_DIR}/${zip_label}"

    # ── Download ─────────────────────────────────────────────
    echo -e "${CYAN}[DOWNLOAD]${RESET} Downloading ${zip_label}.zip (GitHub)..."
    if ! download_file \
            "$zip_url" \
            "$zip_file" \
            "${zip_label}.zip" \
            "$zip_key"; then
        zenity --error \
            --title="Download Failed" \
            --text="❌  Failed to download <b>${zip_label}.zip</b> from GitHub.\n\nPlease check your internet connection and try again." \
            --width=460 \
            2>/dev/null
        echo -e "${RED}[ERROR]${RESET} Download failed."
        return 1
    fi

    # ── Extract ───────────────────────────────────────────────
    mkdir -p "$extract_dir"
    echo -e "${CYAN}[UNZIP]${RESET} Extracting ${zip_label}..."
    unzip -o "$zip_file" -d "$extract_dir"
    local unzip_code=$?

    if [[ $unzip_code -ne 0 ]]; then
        echo -e "${RED}[ERROR]${RESET} Extraction failed (exit code: ${unzip_code})."
        zenity --error \
            --title="Extraction Failed" \
            --text="❌  Failed to extract <b>${zip_label}.zip</b>.\n\nExit code: ${unzip_code}" \
            --width=360 \
            2>/dev/null
        return 1
    fi

    echo -e "${GREEN}[OK]${RESET}  Extraction complete."
    echo -e "${CYAN}[INFO]${RESET} Extracted structure:"
    find "$extract_dir" -maxdepth 4 | sed "s|${extract_dir}||" | head -20

    # ── Find installer script ─────────────────────────────────────────
local setup_script
setup_script=$(find "$extract_dir" -type f \( -name "setup.sh" -o -name "setup-MF.sh" \) | head -n 1)

if [[ -z "$setup_script" ]]; then
    zenity --error \
        --title="Installer Script Not Found" \
        --text="❌  <b>setup.sh</b> or <b>setup-MF.sh</b> was not found inside the ZIP archive.\n\nPlease verify the archive contents." \
        --width=420 \
        2>/dev/null
    echo -e "${RED}[ERROR]${RESET} setup.sh or setup-MF.sh not found inside extracted archive."
    return 1
fi

echo -e "${GREEN}[OK]${RESET} Found: ${setup_script}"

    # ── chmod all .sh ─────────────────────────────────────────
    find "$extract_dir" -type f -name "*.sh" -exec chmod +x {} \;
    echo -e "${GREEN}[OK]${RESET}  chmod +x applied to all .sh files"

    # ── Run ───────────────────────────────────────────────────
    local setup_dir
setup_dir="$(dirname "$setup_script")"

echo -e "${CYAN}[RUN]${RESET} Executing $(basename "$setup_script") from: ${setup_dir}\n"

(
    cd "$setup_dir" &&
    bash "$(basename "$setup_script")"
)
local exit_code=$?
    echo -e "\n${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"

    if [[ $exit_code -eq 0 ]]; then
        echo -e "${GREEN}[DONE]${RESET} ${zip_label} installation completed successfully."
        zenity --info \
            --title="Installation Complete" \
            --text="✅  <b>${zip_label}</b> installed successfully!" \
            --width=360 \
            2>/dev/null
        # ── Log to Google Sheets ───────────────────────────────
        log_to_sheets "$zip_label" "Success"
    else
        echo -e "${RED}[ERROR]${RESET} ${zip_label} installation exited with code ${exit_code}."
        zenity --error \
            --title="Installation Failed" \
            --text="❌  <b>${zip_label}</b> installation failed (exit code: ${exit_code}).\n\nCheck the terminal output for details." \
            --width=400 \
            2>/dev/null
        # ── Log to Google Sheets ───────────────────────────────
        log_to_sheets "$zip_label" "Failed (exit: ${exit_code})"
    fi
}

# ── Main menu ────────────────────────────────────────────────
show_main_menu() {
    while true; do
        local choice
        choice=$(zenity --list \
            --title="IT-Aman — Main Menu" \
            --text="<b>Select an option to continue:</b>" \
            --radiolist \
            --column="" --column="#" --column="Action" \
            TRUE  "1" "Install Printers Tools" \
            --width=520 --height=300 \
            --ok-label="Run ▶" \
            --cancel-label="Exit" \
            2>/dev/null)

        local status=$?
        [[ $status -ne 0 ]] && { echo -e "${YELLOW}[INFO]${RESET} Exiting IT-Aman Launcher. Goodbye!"; exit 0; }

        case "$choice" in
            1) install_printers ;;
            *)
                zenity --warning \
                    --title="No Selection" \
                    --text="Please select an option before clicking <b>Run</b>." \
                    --width=300 \
                    2>/dev/null
                ;;
        esac

        zenity --question \
            --title="IT-Aman Launcher" \
            --text="Would you like to return to the <b>Main Menu</b>?" \
            --ok-label="Main Menu" \
            --cancel-label="Exit" \
            --width=320 \
            2>/dev/null || break
    done

    echo -e "${YELLOW}[INFO]${RESET} Exiting IT-Aman Launcher. Goodbye!"
}

# ════════════════════════════════════════════════════════════
#  Entry Point
# ════════════════════════════════════════════════════════════
check_zenity
check_root
check_wget
check_unzip
check_verifier
itaman_bootstrap
prepare_down_dir
trap cleanup_down_dir EXIT
show_welcome
show_main_menu