#!/usr/bin/env bash
# ==============================================================================
# install-mpkg.sh - System-Wide LFS-Friendly Installer for mpkg v1.5.0
# - ZERO dependency on awk, python3, host curl, host wget, or any package manager.
# - Bootstraps its OWN curl & wget into /usr/lib/mpkg/bin/ (pure-Bash /dev/tcp
#   for HTTP + openssl s_client for HTTPS).
# - /usr/bin/mpkg exclusively uses /usr/lib/mpkg/bin/{curl,wget}.
# - Defaults to Debian unstable (sid) for dependency resolution.
# - Converts every downloaded/local .deb to .mck before installing/running it.
# ==============================================================================
set -Eeuo pipefail
umask 022

UNINSTALL=0
CREATE_USER_REPO=1
ENABLE_DEBIAN=1
REINSTALL_TOOLS=0
SKIP_WGET=0
CURL_TAR=""
WGET_TAR=""

CURL_VER="8.24.0"
WGET_VER="1.25.0"

BIN_PATH="/usr/bin/mpkg"
MPKG_LIB_DIR="/usr/lib/mpkg"
MPKG_BIN_DIR="${MPKG_LIB_DIR}/bin"
MPKG_CURL="${MPKG_BIN_DIR}/curl"
MPKG_WGET="${MPKG_BIN_DIR}/wget"
SHARE_DIR="/usr/share/mpkg"
EXAMPLE_DIR="${SHARE_DIR}/examples"
COMPLETION_DIR="/usr/share/bash-completion/completions"
COMPLETION_PATH="${COMPLETION_DIR}/mpkg"
MAN_DIR="/usr/share/man/man1"
MAN_PATH="${MAN_DIR}/mpkg.1.gz"
PK_HELPER_DIR="/usr/share/PackageKit/helpers/mpkg"
PK_HELPER_PATH="${PK_HELPER_DIR}/mpkgBackend.sh"
ETC_DIR="/etc/mpkg"
DB_DIR="/var/lib/mpkg"
CACHE_DIR="/var/cache/mpkg"
USER_REPO_DIR="/srv/mpkg-user"

info() { printf '[install-mpkg] :: %s\n' "$*"; }
warn() { printf '[install-mpkg] WARN: %s\n' "$*" >&2; }
die()  { printf '[install-mpkg] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: sudo $0 [options]

Options:
  --no-user-repo      Skip creating ${USER_REPO_DIR}
  --no-debian         Do not enable Debian unstable repo in ${ETC_DIR}/repos.conf
  --skip-wget         Only install private curl (skip building private wget)
  --reinstall-tools   Force re-download/rebuild of private curl and wget
  --curl-tar=/path    Use a local static-curl .tar.xz or curl source tarball (offline)
  --wget-tar=/path    Use a local GNU wget source tarball (offline)
  --uninstall         Remove system-wide mpkg & private curl/wget (keeps /etc/mpkg & /var/lib/mpkg)
  -h, --help          Show this help message
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --no-user-repo)    CREATE_USER_REPO=0; shift ;;
        --no-debian)       ENABLE_DEBIAN=0; shift ;;
        --skip-wget)       SKIP_WGET=1; shift ;;
        --reinstall-tools) REINSTALL_TOOLS=1; shift ;;
        --curl-tar=*)      CURL_TAR="${1#--curl-tar=}"; shift ;;
        --wget-tar=*)      WGET_TAR="${1#--wget-tar=}"; shift ;;
        --uninstall)       UNINSTALL=1; shift ;;
        -h|--help)         usage; exit 0 ;;
        *)                 die "Unknown option: $1 (see --help)" ;;
    esac
done

# --- Require Root for System-Wide Install -------------------------------------
if (( EUID != 0 )); then
    die "System-wide installation requires root. Run: sudo $0"
fi

# --- Uninstall Mode -----------------------------------------------------------
if (( UNINSTALL == 1 )); then
    info "Removing system-wide mpkg files and private curl/wget..."
    rm -f "$BIN_PATH" "$COMPLETION_PATH" "$MAN_PATH" "$PK_HELPER_PATH"
    rm -rf "$SHARE_DIR" "$PK_HELPER_DIR" "$MPKG_LIB_DIR"
    info "Uninstall complete."
    info "Preserved user data/config: ${ETC_DIR}, ${DB_DIR}, ${CACHE_DIR}, ${USER_REPO_DIR}"
    exit 0
fi

# --- Check Base Utilities (NO awk, curl, wget, python3, or package managers) --
info "Checking LFS base utilities (no awk/curl/wget/python3 required)..."
missing=()
for cmd in bash ar tar sed grep find sort sha256sum gzip head tr cat; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
if (( ${#missing[@]} > 0 )); then
    die "Missing required base tools: ${missing[*]}"
fi
if ! command -v xz >/dev/null 2>&1; then
    warn "'xz' not found (optional). Needed to unpack .tar.xz static-curl archives or Debian Packages.xz."
fi
if ! command -v openssl >/dev/null 2>&1; then
    warn "'openssl' not found (optional). Plain HTTP bootstrap still works via /dev/tcp; HTTPS bootstrap needs openssl."
fi

detect_debian_arches() {
    case "$(uname -m)" in
        x86_64)              printf 'amd64 i386\n' ;;
        aarch64|arm64)       printf 'arm64 armhf\n' ;;
        armv7l|armv6l)       printf 'armhf\n' ;;
        i386|i486|i586|i686) printf 'i386\n' ;;
        riscv64)             printf 'riscv64\n' ;;
        *)                   uname -m ;;
    esac
}
DEBIAN_ARCHES="$(detect_debian_arches)"

detect_static_curl_arch() {
    case "$(uname -m)" in
        x86_64)              printf 'x86_64\n' ;;
        aarch64|arm64)       printf 'aarch64\n' ;;
        armv7l|armv7*)       printf 'armv7\n' ;;
        armv5*)              printf 'armv5\n' ;;
        i386|i486|i586|i686) printf 'i686\n' ;;
        riscv64)             printf 'riscv64\n' ;;
        *)                   printf '\n' ;;
    esac
}

# --- Pure-Bash Bootstrap Downloader (NO awk / host curl / wget / python3) -----
bootstrap_http_get() {
    local url="$1" dest="$2" depth="${3:-0}"
    (( depth < 8 )) || { warn "Too many redirects while fetching: $url"; return 1; }

    local proto rest hostport path host port
    proto="${url%%://*}"
    rest="${url#*://}"
    if [[ "$rest" == */* ]]; then
        hostport="${rest%%/*}"
        path="/${rest#*/}"
    else
        hostport="$rest"
        path="/"
    fi
    if [[ "$hostport" == *:* ]]; then
        host="${hostport%%:*}"
        port="${hostport#*:}"
    else
        host="$hostport"
        [[ "$proto" == "https" ]] && port="443" || port="80"
    fi

    local tmp_resp
    tmp_resp="$(mktemp /tmp/mpkg.boot.XXXXXX)"
    local req="GET ${path} HTTP/1.1\r\nHost: ${host}\r\nUser-Agent: mpkg-bootstrap/1.5\r\nAccept: */*\r\nConnection: close\r\n\r\n"

    if [[ "$proto" == "http" ]]; then
        if ! { exec 3<>"/dev/tcp/${host}/${port}"; } 2>/dev/null; then
            rm -f "$tmp_resp"
            warn "TCP connection failed to ${host}:${port} (Bash built with --enable-net-redirections?)"
            return 1
        fi
        printf '%b' "$req" >&3
        cat <&3 > "$tmp_resp"
        exec 3<&- 3>&-
    elif [[ "$proto" == "https" ]]; then
        if ! command -v openssl >/dev/null 2>&1; then
            rm -f "$tmp_resp"
            warn "Cannot fetch HTTPS URL without openssl: $url"
            return 1
        fi
        printf '%b' "$req" | openssl s_client -quiet -ign_eof -connect "${host}:${port}" -servername "$host" > "$tmp_resp" 2>/dev/null || true
    else
        rm -f "$tmp_resp"
        warn "Unsupported URL scheme: $proto"
        return 1
    fi

    if [[ ! -s "$tmp_resp" ]]; then
        rm -f "$tmp_resp"
        warn "Empty response from ${host}:${port}"
        return 1
    fi

    local status_line code="" location="" chunked=0 line key val
    LC_ALL=C exec 3<"$tmp_resp"
    if ! LC_ALL=C IFS= read -r -u 3 status_line; then
        exec 3<&-
        rm -f "$tmp_resp"
        return 1
    fi
    status_line="${status_line%$'\r'}"
    read -r _ code _ <<< "$status_line"

    while LC_ALL=C IFS= read -r -u 3 line; do
        line="${line%$'\r'}"
        [[ -z "$line" ]] && break
        key="${line%%:*}"
        key="${key,,}"
        val="${line#*:}"
        val="${val#"${val%%[![:space:]]*}"}"
        case "$key" in
            location)          location="$val" ;;
            transfer-encoding) [[ "${val,,}" == *chunked* ]] && chunked=1 ;;
        esac
    done

    case "$code" in
        301|302|303|307|308)
            exec 3<&-
            rm -f "$tmp_resp"
            [[ -n "$location" ]] || { warn "Redirect ($code) missing Location header"; return 1; }
            if [[ "$location" == /* ]]; then
                location="${proto}://${hostport}${location}"
            elif [[ "$location" != http://* && "$location" != https://* ]]; then
                location="${proto}://${hostport}/${location}"
            fi
            bootstrap_http_get "$location" "$dest" $((depth + 1))
            return $?
            ;;
        200)
            if (( chunked == 1 )); then
                : > "$dest"
                local hex_len chunk_len crlf
                while LC_ALL=C IFS= read -r -u 3 hex_len; do
                    hex_len="${hex_len%$'\r'}"
                    hex_len="${hex_len%%;*}"
                    hex_len="${hex_len#"${hex_len%%[![:space:]]*}"}"
                    hex_len="${hex_len%"${hex_len##*[![:space:]]}"}"
                    [[ -z "$hex_len" ]] && continue
                    chunk_len=$(( 16#$hex_len ))
                    (( chunk_len == 0 )) && break
                    LC_ALL=C head -c "$chunk_len" <&3 >> "$dest" || break
                    LC_ALL=C IFS= read -r -u 3 crlf || true
                done
            else
                cat <&3 > "$dest"
            fi
            exec 3<&-
            rm -f "$tmp_resp"
            [[ -s "$dest" ]]
            return $?
            ;;
        *)
            exec 3<&-
            rm -f "$tmp_resp"
            warn "HTTP error fetching $url: ${status_line:-unknown}"
            return 1
            ;;
    esac
}

bootstrap_redirect_url() {
    local url="$1"
    local proto rest hostport path host port
    proto="${url%%://*}"
    rest="${url#*://}"
    hostport="${rest%%/*}"
    path="/${rest#*/}"
    host="${hostport%%:*}"
    port="443"
    [[ "$proto" == "http" ]] && port="80"
    [[ "$hostport" == *:* ]] && port="${hostport#*:}"

    local req="HEAD ${path} HTTP/1.1\r\nHost: ${host}\r\nUser-Agent: mpkg-bootstrap/1.5\r\nConnection: close\r\n\r\n"
    local hdrs=""
    if [[ "$proto" == "https" ]] && command -v openssl >/dev/null 2>&1; then
        hdrs="$(printf '%b' "$req" | openssl s_client -quiet -ign_eof -connect "${host}:${port}" -servername "$host" 2>/dev/null || true)"
    elif [[ "$proto" == "http" ]]; then
        if { exec 3<>"/dev/tcp/${host}/${port}"; } 2>/dev/null; then
            printf '%b' "$req" >&3
            hdrs="$(cat <&3 || true)"
            exec 3<&- 3>&-
        fi
    fi

    local hline hkey hval
    while IFS= read -r hline || [[ -n "$hline" ]]; do
        hline="${hline%$'\r'}"
        [[ "$hline" == *:* ]] || continue
        hkey="${hline%%:*}"
        if [[ "${hkey,,}" == "location" ]]; then
            hval="${hline#*:}"
            hval="${hval#"${hval%%[![:space:]]*}"}"
            printf '%s\n' "$hval"
            break
        fi
    done <<< "$hdrs"
}

bootstrap_download() {
    local url="$1" dest="$2"
    if [[ "$url" == file://* ]]; then
        cp -f "${url#file://}" "$dest"
        return $?
    fi
    if [[ -x "$MPKG_CURL" ]]; then
        "$MPKG_CURL" -fSLsS --retry 2 --connect-timeout 20 -o "$dest" "$url" && [[ -s "$dest" ]]
        return $?
    fi
    bootstrap_http_get "$url" "$dest"
}

# --- Create System Directories ------------------------------------------------
info "Creating system directories..."
install -d -m 0755 -o root -g root \
    /usr/bin \
    "$MPKG_LIB_DIR" \
    "$MPKG_BIN_DIR" \
    "$SHARE_DIR" \
    "$EXAMPLE_DIR" \
    "$COMPLETION_DIR" \
    "$MAN_DIR" \
    "$PK_HELPER_DIR" \
    "$ETC_DIR" \
    "$DB_DIR" \
    "${DB_DIR}/lists" \
    "${DB_DIR}/installed" \
    "$CACHE_DIR"

if (( CREATE_USER_REPO == 1 )); then
    install -d -m 0755 -o root -g root "$USER_REPO_DIR"
fi

# --- Bootstrap Private curl -> /usr/lib/mpkg/bin/curl -------------------------
install_private_curl() {
    if (( REINSTALL_TOOLS == 0 )) && [[ -x "$MPKG_CURL" ]] && "$MPKG_CURL" --version >/dev/null 2>&1; then
        info "Private curl already installed: $MPKG_CURL"
        return 0
    fi

    local work archive="" curl_arch tag src_dir
    work="$(mktemp -d /tmp/mpkg.curl.XXXXXX)"
    trap 'rm -rf "$work"' RETURN

    if [[ -n "$CURL_TAR" ]]; then
        [[ -f "$CURL_TAR" ]] || die "Provided --curl-tar not found: $CURL_TAR"
        archive="$CURL_TAR"
        info "Using local curl archive: $archive"
    else
        curl_arch="$(detect_static_curl_arch)"
        archive="${work}/curl.tar.xz"
        if [[ -n "$curl_arch" ]] && command -v xz >/dev/null 2>&1; then
            local static_url="https://github.com/stunnel/static-curl/releases/download/${CURL_VER}/curl-linux-${curl_arch}-musl-${CURL_VER}.tar.xz"
            info "Downloading private static curl (${curl_arch}) -> ${MPKG_CURL}"
            if ! bootstrap_download "$static_url" "$archive"; then
                info "Pinned static-curl ${CURL_VER} unavailable, checking latest release tag..."
                local loc
                loc="$(bootstrap_redirect_url "https://github.com/stunnel/static-curl/releases/latest" || true)"
                tag="${loc##*/}"
                if [[ -n "$tag" && "$tag" != "latest" ]]; then
                    static_url="https://github.com/stunnel/static-curl/releases/download/${tag}/curl-linux-${curl_arch}-musl-${tag}.tar.xz"
                    info "Downloading static curl ${tag}..."
                    bootstrap_download "$static_url" "$archive" || rm -f "$archive"
                else
                    rm -f "$archive"
                fi
            fi
        fi

        if [[ ! -s "$archive" ]]; then
            if command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1; then
                info "Static curl download unavailable — downloading official curl source to build privately..."
                archive="${work}/curl-src.tar.gz"
                bootstrap_download "http://curl.se/download/curl-${CURL_VER}.tar.gz" "$archive" || \
                    bootstrap_download "https://curl.se/download/curl-${CURL_VER}.tar.gz" "$archive" || \
                    die "Failed to download curl (both static binary and source). Try passing --curl-tar=/path."
            else
                die "Could not download static curl, and gcc/make are unavailable to build from source."
            fi
        fi
    fi

    mkdir -p "$work/extract"
    tar -xf "$archive" -C "$work/extract"

    if [[ -f "$work/extract/curl" && ! -f "$work/extract/configure" ]]; then
        install -m 0755 -o root -g root "$work/extract/curl" "$MPKG_CURL"
    else
        src_dir="$(find "$work/extract" -mindepth 1 -maxdepth 2 -name 'configure' -printf '%h\n' | head -n1)"
        [[ -n "$src_dir" ]] || die "Unrecognized curl archive layout: $archive"
        command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1 || \
            die "gcc and make are required to compile curl from source"
        info "Compiling private curl into ${MPKG_LIB_DIR}..."
        local jobs
        jobs="$(nproc 2>/dev/null || printf '2')"
        (
            cd "$src_dir"
            if ./configure --prefix="$MPKG_LIB_DIR" --disable-static --with-openssl --without-libpsl >/tmp/mpkg-curl-cfg.log 2>&1; then
                make -j"$jobs" >/tmp/mpkg-curl-build.log 2>&1
                make install >/dev/null 2>&1
            elif ./configure --prefix="$MPKG_LIB_DIR" --disable-static --without-ssl --without-libpsl >/tmp/mpkg-curl-cfg.log 2>&1; then
                warn "Built private curl without SSL headers (install openssl headers + --reinstall-tools for HTTPS)."
                make -j"$jobs" >/tmp/mpkg-curl-build.log 2>&1
                make install >/dev/null 2>&1
            else
                tail -n 20 /tmp/mpkg-curl-cfg.log >&2 || true
                die "curl configure failed (see /tmp/mpkg-curl-cfg.log)"
            fi
        )
    fi

    [[ -x "$MPKG_CURL" ]] || die "Private curl binary missing after install: $MPKG_CURL"
    info "Private curl ready: $("$MPKG_CURL" --version | head -n1)"
}

# --- Bootstrap Private wget -> /usr/lib/mpkg/bin/wget -------------------------
install_private_wget() {
    if (( SKIP_WGET == 1 )); then
        info "Skipping private wget (--skip-wget)."
        return 0
    fi
    if (( REINSTALL_TOOLS == 0 )) && [[ -x "$MPKG_WGET" ]] && "$MPKG_WGET" --version >/dev/null 2>&1; then
        info "Private wget already installed: $MPKG_WGET"
        return 0
    fi

    if [[ -z "$WGET_TAR" ]] && { ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; }; then
        warn "gcc/make not found — skipping private wget build (private static curl is installed and active)."
        return 0
    fi

    local work archive src_dir
    work="$(mktemp -d /tmp/mpkg.wget.XXXXXX)"
    trap 'rm -rf "$work"' RETURN

    if [[ -n "$WGET_TAR" ]]; then
        [[ -f "$WGET_TAR" ]] || die "Provided --wget-tar not found: $WGET_TAR"
        archive="$WGET_TAR"
        info "Using local wget archive: $archive"
    else
        archive="${work}/wget-${WGET_VER}.tar.gz"
        info "Downloading GNU wget ${WGET_VER} source -> private build in ${MPKG_LIB_DIR}"
        if ! bootstrap_download "http://ftp.gnu.org/gnu/wget/wget-${WGET_VER}.tar.gz" "$archive"; then
            bootstrap_download "https://ftp.gnu.org/gnu/wget/wget-${WGET_VER}.tar.gz" "$archive" || \
            bootstrap_download "https://ftpmirror.gnu.org/gnu/wget/wget-${WGET_VER}.tar.gz" "$archive" || {
                warn "Failed to download GNU wget source — continuing with private curl only."
                return 0
            }
        fi
    fi

    mkdir -p "$work/extract"
    tar -xf "$archive" -C "$work/extract"

    if [[ -f "$work/extract/wget" && ! -f "$work/extract/configure" ]]; then
        install -m 0755 -o root -g root "$work/extract/wget" "$MPKG_WGET"
        info "Private wget ready: $("$MPKG_WGET" --version | head -n1)"
        return 0
    fi

    src_dir="$(find "$work/extract" -mindepth 1 -maxdepth 2 -name 'configure' -printf '%h\n' | head -n1)"
    if [[ -z "$src_dir" ]]; then
        warn "Could not find configure script in wget tarball — continuing with private curl only."
        return 0
    fi

    command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1 || {
        warn "gcc/make not available — skipping private wget build."
        return 0
    }

    info "Compiling private wget into ${MPKG_LIB_DIR}..."
    local jobs ssl_opt=""
    jobs="$(nproc 2>/dev/null || printf '2')"
    (
        cd "$src_dir"
        if ./configure --prefix="$MPKG_LIB_DIR" --sysconfdir="$ETC_DIR" --disable-nls --without-libpsl --with-ssl=openssl >/tmp/mpkg-wget-cfg.log 2>&1; then
            ssl_opt="openssl"
        elif ./configure --prefix="$MPKG_LIB_DIR" --sysconfdir="$ETC_DIR" --disable-nls --without-libpsl --with-ssl=gnutls >/tmp/mpkg-wget-cfg.log 2>&1; then
            ssl_opt="gnutls"
        elif ./configure --prefix="$MPKG_LIB_DIR" --sysconfdir="$ETC_DIR" --disable-nls --without-libpsl --with-ssl=no >/tmp/mpkg-wget-cfg.log 2>&1; then
            ssl_opt="none"
        else
            tail -n 15 /tmp/mpkg-wget-cfg.log >&2 || true
            exit 1
        fi
        make -j"$jobs" >/tmp/mpkg-wget-build.log 2>&1
        make install >/dev/null 2>&1
        info "Private wget built (ssl=${ssl_opt})"
    ) || {
        warn "Private wget build failed (see /tmp/mpkg-wget-*.log) — continuing with private curl only."
        return 0
    }

    if [[ -x "$MPKG_WGET" ]]; then
        info "Private wget ready: $("$MPKG_WGET" --version | head -n1)"
    fi
}

install_private_curl
install_private_wget

# --- Install mpkg Binary (ZERO awk) -------------------------------------------
info "Installing mpkg -> ${BIN_PATH}"
cat > "$BIN_PATH" <<'__MPKG_SCRIPT__'
#!/usr/bin/env bash
# ==============================================================================
# mpkg - Standalone Pure-Bash Package Management System (NO awk required!)
# Uses ONLY its own private curl/wget in /usr/lib/mpkg/bin/ (not host tools).
# Zero dependency on apt, dpkg, pacman, rpm, awk, python3, or host curl/wget.
# Defaults to Debian unstable (sid) for dependency resolution.
# Converts every downloaded or local .deb file to .mck before running it.
# ==============================================================================
set -Eeuo pipefail

VERSION="1.5.0"
SEP=$'\x1f'

# Private isolated downloaders installed by install-mpkg.sh
MPKG_LIB_DIR="/usr/lib/mpkg"
MPKG_CURL="${MPKG_LIB_DIR}/bin/curl"
MPKG_WGET="${MPKG_LIB_DIR}/bin/wget"

# --- Defaults -----------------------------------------------------------------
INSTALL_DIR="/"
MULTILIB=1
RESOLVE_DEPS=1
JOBS=4
ACTION=""
REPO_FILTER=""
TARGETS=()
TMP_DIRS=()
_DEBIAN_AUTO_UPDATED=0

# --- Cleanup ------------------------------------------------------------------
cleanup() {
    local d
    for d in "${TMP_DIRS[@]:-}"; do
        [[ -n "$d" && -d "$d" ]] && rm -rf "$d"
    done
}
trap cleanup EXIT

mktmpdir() {
    local d
    d="$(mktemp -d /tmp/mpkg.XXXXXX)"
    TMP_DIRS+=("$d")
    printf '%s\n' "$d"
}

safe_filename() {
    printf '%s' "$1" | sed 's#[/:|[:space:]]#-#g'
}

trim() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

sha256_of() {
    local out
    out="$(sha256sum "$1")"
    printf '%s\n' "${out%% *}"
}

# --- Logging ------------------------------------------------------------------
log()  { printf '[mpkg] %s\n' "$*" >&2; }
info() { printf '[mpkg] :: %s\n' "$*" >&2; }
warn() { printf '[mpkg] WARN: %s\n' "$*" >&2; }
die()  { printf '[mpkg] ERROR: %s\n' "$*" >&2; exit 1; }

# --- Environment Setup --------------------------------------------------------
is_readonly_action() {
    case "$ACTION" in
        list|search|info|repo-list|convert-deb|pack) return 0 ;;
        *) return 1 ;;
    esac
}

init_paths() {
    INSTALL_DIR="${INSTALL_DIR:-/}"
    if [[ "$INSTALL_DIR" != "/" ]]; then
        INSTALL_DIR="${INSTALL_DIR%/}"
    fi

    if [[ "$INSTALL_DIR" == "/" ]]; then
        DB_DIR="/var/lib/mpkg"
        CACHE_DIR="/var/cache/mpkg"
        ETC_DIR="/etc/mpkg"
    else
        DB_DIR="${INSTALL_DIR}/var/lib/mpkg"
        CACHE_DIR="${INSTALL_DIR}/var/cache/mpkg"
        if [[ -f "${INSTALL_DIR}/etc/mpkg/repos.conf" ]]; then
            ETC_DIR="${INSTALL_DIR}/etc/mpkg"
        elif [[ -f "/etc/mpkg/repos.conf" ]]; then
            ETC_DIR="/etc/mpkg"
        else
            ETC_DIR="${INSTALL_DIR}/etc/mpkg"
        fi
    fi

    LISTS_DIR="${DB_DIR}/lists"
    INSTALLED_DIR="${DB_DIR}/installed"
    REPO_CONF="${ETC_DIR}/repos.conf"

    if ! is_readonly_action; then
        mkdir -p "$DB_DIR" "$LISTS_DIR" "$INSTALLED_DIR" "$CACHE_DIR" "$ETC_DIR" 2>/dev/null || \
            die "Cannot write to $DB_DIR (try running with sudo or pass --install-dir=/path)"
        if [[ ! -w "$DB_DIR" ]]; then
            die "No write permission on $DB_DIR (try running with sudo or pass --install-dir=/path)"
        fi
        if [[ ! -f "$REPO_CONF" ]]; then
            local darches
            darches="$(get_active_arches)"
            darches="${darches% all}"
            cat > "$REPO_CONF" <<EOF
# mpkg repository configuration
# Format: type|name|url|suite|component(s)|arches
#   type: main (maintainer/Debian) or user (user uploads)
#   Note: Debian unstable (sid) does not have -updates or -security suites.
main|debian-unstable|http://deb.debian.org/debian|unstable|main|${darches}
user|local-user|file:///srv/mpkg-user|/|main|${darches} all
EOF
        fi
    fi
}

check_tools() {
    local missing=()
    local t
    for t in ar tar sed grep find sort sha256sum gzip; do
        command -v "$t" >/dev/null 2>&1 || missing+=("$t")
    done
    # Strictly require mpkg's OWN curl/wget (never host system's)
    if [[ ! -x "$MPKG_CURL" && ! -x "$MPKG_WGET" ]]; then
        missing+=("${MPKG_CURL} (or ${MPKG_WGET}) — re-run install-mpkg.sh")
    fi
    if (( ${#missing[@]} > 0 )); then
        die "Missing required tool: ${missing[*]}"
    fi
}

# --- Architecture & Multilib --------------------------------------------------
detect_primary_arch() {
    case "$(uname -m)" in
        x86_64)              printf 'amd64\n' ;;
        aarch64|arm64)       printf 'arm64\n' ;;
        armv7l|armv6l)       printf 'armhf\n' ;;
        i386|i486|i586|i686) printf 'i386\n' ;;
        riscv64)             printf 'riscv64\n' ;;
        *)                   uname -m ;;
    esac
}

get_active_arches() {
    local primary
    primary="$(detect_primary_arch)"
    if (( MULTILIB == 1 )); then
        case "$primary" in
            amd64) printf 'amd64 i386 all\n' ;;
            arm64) printf 'arm64 armhf all\n' ;;
            *)     printf '%s all\n' "$primary" ;;
        esac
    else
        printf '%s all\n' "$primary"
    fi
}

# --- Version Comparison (no dpkg, no awk) -------------------------------------
ver_gt() {
    local v1="$1" v2="$2"
    [[ "$v1" == "$v2" ]] && return 1
    local e1=0 e2=0 r1="$v1" r2="$v2"
    if [[ "$v1" == *:* ]]; then e1="${v1%%:*}"; r1="${v1#*:}"; fi
    if [[ "$v2" == *:* ]]; then e2="${v2%%:*}"; r2="${v2#*:}"; fi
    if (( e1 != e2 )); then
        (( e1 > e2 ))
        return
    fi
    local first
    first="$(printf '%s\n%s\n' "$r1" "$r2" | sort -V | head -n1)"
    [[ "$first" == "$r2" ]]
}

# --- Archive Helpers (.deb & .mck) --------------------------------------------
extract_tar() {
    local archive="$1" dest="$2"
    case "$archive" in
        *.zst)
            command -v zstd >/dev/null 2>&1 || die "zstd required to extract $archive"
            zstd -dc "$archive" | tar -x --keep-directory-symlink -C "$dest"
            ;;
        *)
            tar -x --keep-directory-symlink -f "$archive" -C "$dest"
            ;;
    esac
}

list_tar() {
    local archive="$1"
    case "$archive" in
        *.zst)
            command -v zstd >/dev/null 2>&1 || die "zstd required to read $archive"
            zstd -dc "$archive" | tar -t
            ;;
        *)
            tar -tf "$archive"
            ;;
    esac
}

unpack_pkg_archive() {
    local pkgfile="$1" outdir="$2"
    [[ -f "$pkgfile" ]] || die "Package file not found: $pkgfile"

    local magic
    magic="$(head -c 7 "$pkgfile" 2>/dev/null || true)"
    [[ "$magic" == "!<arch>" ]] || die "Not a valid .deb/.mck archive: $pkgfile"

    local abs_pkg
    abs_pkg="$(cd "$(dirname "$pkgfile")" && pwd)/$(basename "$pkgfile")"
    (cd "$outdir" && ar x "$abs_pkg") || die "Failed to extract archive: $pkgfile"

    mkdir -p "$outdir/control"
    local ctrl_tar data_tar
    ctrl_tar="$(find "$outdir" -maxdepth 1 -name 'control.tar*' | head -n1)"
    data_tar="$(find "$outdir" -maxdepth 1 -name 'data.tar*' | head -n1)"

    [[ -n "$ctrl_tar" ]] || die "Missing control archive inside $pkgfile"
    [[ -n "$data_tar" ]] || die "Missing data archive inside $pkgfile"

    extract_tar "$ctrl_tar" "$outdir/control"
    [[ -f "$outdir/control/control" ]] || die "Missing control file inside $pkgfile"
}

# Pure-Bash RFC822/Deb822 field reader (handles folded multi-line continuations)
control_get() {
    local file="$1" field="$2"
    local target_lc="${field,,}"
    local found=0 out="" line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if (( found == 1 )); then
            if [[ "$line" == " "* || "$line" == $'\t'* ]]; then
                line="${line#"${line%%[![:space:]]*}"}"
                line="${line%"${line##*[![:space:]]}"}"
                out="${out} ${line}"
                continue
            else
                break
            fi
        fi
        if [[ "$line" == *:* ]]; then
            key="${line%%:*}"
            if [[ "${key,,}" == "$target_lc" ]]; then
                val="${line#*:}"
                val="${val#"${val%%[![:space:]]*}"}"
                val="${val%"${val##*[![:space:]]}"}"
                out="$val"
                found=1
            fi
        fi
    done < "$file"
    (( found == 1 )) && printf '%s\n' "$out"
    return 0
}

resolve_abs_path() {
    local p="$1"
    local dir base
    dir="$(dirname "$p")"
    base="$(basename "$p")"
    mkdir -p "$dir" || die "Cannot create output directory: $dir"
    dir="$(cd "$dir" && pwd)"
    if [[ "$dir" == "/" ]]; then
        printf '/%s\n' "$base"
    else
        printf '%s/%s\n' "$dir" "$base"
    fi
}

# Parallel-safe helper: converts any .deb file into a verified .mck archive.
convert_deb_quiet() {
    local src_deb="$1" dst_mck="$2" orig_name="${3:-$(basename "$src_deb")}"
    [[ -f "$src_deb" ]] || return 1

    local magic
    magic="$(head -c 7 "$src_deb" 2>/dev/null || true)"
    if [[ "$magic" != "!<arch>" ]]; then
        warn "Not a valid .deb archive: $orig_name"
        return 1
    fi

    local work
    work="$(mktemp -d /tmp/mpkg.conv.XXXXXX)"

    local abs_src abs_dst
    abs_src="$(cd "$(dirname "$src_deb")" && pwd)/$(basename "$src_deb")"
    abs_dst="$(resolve_abs_path "$dst_mck")"

    if ! (cd "$work" && ar x "$abs_src" 2>"$work/ar.err"); then
        cat "$work/ar.err" >&2 || true
        rm -rf "$work"
        return 1
    fi

    local ctrl_tar data_tar
    ctrl_tar="$(find "$work" -maxdepth 1 -name 'control.tar*' | head -n1)"
    data_tar="$(find "$work" -maxdepth 1 -name 'data.tar*' | head -n1)"
    if [[ -z "$ctrl_tar" || -z "$data_tar" ]]; then
        warn "Missing control.tar* or data.tar* inside $orig_name"
        rm -rf "$work"
        return 1
    fi

    mkdir -p "$work/control"
    if ! extract_tar "$ctrl_tar" "$work/control"; then
        rm -rf "$work"
        return 1
    fi
    if [[ ! -f "$work/control/control" ]]; then
        warn "Missing control file inside $orig_name"
        rm -rf "$work"
        return 1
    fi

    printf '2.0\n' > "$work/debian-binary"
    printf 'format=mck-1\nconverted-from=%s\n' "$orig_name" > "$work/mpkg-meta"
    grep -qi '^X-Mpkg-Format:' "$work/control/control" || \
        printf 'X-Mpkg-Format: mck-1\n' >> "$work/ctrl_tmp" 2>/dev/null || true
    rm -f "$work/ctrl_tmp"
    grep -qi '^X-Mpkg-Format:' "$work/control/control" || \
        printf 'X-Mpkg-Format: mck-1\n' >> "$work/control/control"

    if ! tar -czf "$work/control.tar.gz" -C "$work/control" .; then
        rm -rf "$work"
        return 1
    fi

    rm -f "$abs_dst"
    if ! (cd "$work" && ar rcs "$abs_dst" debian-binary control.tar.gz "$(basename "$data_tar")" mpkg-meta 2>"$work/ar.err"); then
        cat "$work/ar.err" >&2 || true
        rm -rf "$work"
        return 1
    fi

    rm -rf "$work"
    [[ -s "$abs_dst" ]]
}

# --- Download Engine (Uses ONLY /usr/lib/mpkg/bin/{curl,wget}) ----------------
download_one() {
    local url="$1" dest="$2" expected_sha="${3:-}"
    local tmp="${dest}.part"

    if [[ "$url" == file://* ]]; then
        cp -f "${url#file://}" "$tmp" || { rm -f "$tmp"; return 1; }
    elif [[ -x "$MPKG_CURL" ]]; then
        "$MPKG_CURL" -fSLsS --retry 2 --connect-timeout 15 -o "$tmp" "$url" || { rm -f "$tmp"; return 1; }
    elif [[ -x "$MPKG_WGET" ]]; then
        "$MPKG_WGET" -T 15 -t 2 -nv -O "$tmp" "$url" || { rm -f "$tmp"; return 1; }
    else
        warn "No private mpkg curl/wget available in ${MPKG_LIB_DIR}/bin"
        rm -f "$tmp"
        return 1
    fi

    if [[ -n "$expected_sha" ]]; then
        local actual_sha
        actual_sha="$(sha256_of "$tmp")"
        if [[ "$actual_sha" != "$expected_sha" ]]; then
            warn "SHA256 mismatch for $(basename "$dest"): expected $expected_sha, got $actual_sha"
            rm -f "$tmp"
            return 1
        fi
    fi

    local clean_url="${url%%\?*}"
    local needs_convert=0
    if [[ "$clean_url" == *.[dD][eE][bB] ]]; then
        needs_convert=1
    elif [[ "$dest" == *.[mM][cC][kK] ]] && [[ "$(head -c 7 "$tmp" 2>/dev/null || true)" == "!<arch>" ]]; then
        if ! ar t "$tmp" 2>/dev/null | grep -qx 'mpkg-meta'; then
            needs_convert=1
        fi
    fi

    if (( needs_convert == 1 )); then
        info "Converting downloaded .deb -> .mck: $(basename "$dest")"
        if ! convert_deb_quiet "$tmp" "${dest}.conv" "$(basename "$clean_url")"; then
            warn "Failed to convert downloaded .deb: $(basename "$clean_url")"
            rm -f "$tmp" "${dest}.conv"
            return 1
        fi
        mv -f "${dest}.conv" "$dest"
        rm -f "$tmp"
    else
        mv -f "$tmp" "$dest"
    fi
}

parallel_download() {
    local queue=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && queue+=("$line")
    done

    (( ${#queue[@]} == 0 )) && return 0

    local pids=()
    local failed=0
    local has_wait_n=0
    if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )); then
        has_wait_n=1
    fi

    local item url dest sha
    for item in "${queue[@]}"; do
        IFS='|' read -r url dest sha <<< "$item"
        info "Downloading: $(basename "$url")"
        download_one "$url" "$dest" "$sha" &
        pids+=("$!")

        if (( ${#pids[@]} >= JOBS )); then
            if (( has_wait_n == 1 )); then
                wait -n || failed=1
                local alive=() p
                for p in "${pids[@]}"; do
                    kill -0 "$p" 2>/dev/null && alive+=("$p")
                done
                pids=("${alive[@]}")
            else
                wait "${pids[0]}" || failed=1
                pids=("${pids[@]:1}")
            fi
        fi
    done

    local p
    for p in "${pids[@]:-}"; do
        wait "$p" || failed=1
    done

    return "$failed"
}

download_index_one() {
    local base_idx="$1" dest_raw="$2" label="$3"
    base_idx="${base_idx%/}"

    local candidates=()
    if command -v xz >/dev/null 2>&1; then
        candidates+=("${base_idx}/Packages.xz")
    fi
    candidates+=("${base_idx}/Packages.gz" "${base_idx}/Packages")

    local u tmp errlog="${dest_raw}.err"
    : > "$errlog"
    for u in "${candidates[@]}"; do
        tmp="${dest_raw}.part"
        rm -f "$tmp"
        if [[ "$u" == file://* ]]; then
            local fpath="${u#file://}"
            if [[ -f "$fpath" ]] && cp -f "$fpath" "$tmp" 2>>"$errlog"; then
                mv -f "$tmp" "$dest_raw"
                rm -f "$errlog"
                info "Fetched index: $label ($u)"
                return 0
            fi
        elif [[ -x "$MPKG_CURL" ]]; then
            if "$MPKG_CURL" -fSLsS --retry 2 --connect-timeout 15 -o "$tmp" "$u" 2>>"$errlog" && [[ -s "$tmp" ]]; then
                mv -f "$tmp" "$dest_raw"
                rm -f "$errlog"
                info "Fetched index: $label ($u)"
                return 0
            fi
        elif [[ -x "$MPKG_WGET" ]]; then
            if "$MPKG_WGET" -T 15 -t 2 -nv -O "$tmp" "$u" 2>>"$errlog" && [[ -s "$tmp" ]]; then
                mv -f "$tmp" "$dest_raw"
                rm -f "$errlog"
                info "Fetched index: $label ($u)"
                return 0
            fi
        fi
        rm -f "$tmp"
    done

    warn "Failed to fetch index for ${label} (base: ${base_idx})"
    if [[ -s "$errlog" ]]; then
        tail -n 3 "$errlog" | sed 's/^/  /' >&2
    fi
    rm -f "$errlog"
    return 1
}

# --- Package Format Commands (.mck / .deb) ------------------------------------
cmd_pack_mck() {
    local srcdir="$1" out="${2:-}"
    [[ -d "$srcdir" ]] || die "Directory not found: $srcdir"
    [[ -f "$srcdir/control/control" ]] || die "Expected $srcdir/control/control"

    local pkg ver arch
    pkg="$(control_get "$srcdir/control/control" "Package")"
    ver="$(control_get "$srcdir/control/control" "Version")"
    arch="$(control_get "$srcdir/control/control" "Architecture")"
    [[ -n "$pkg" && -n "$ver" ]] || die "control must define Package and Version"
    arch="${arch:-all}"
    out="${out:-$(safe_filename "${pkg}_${ver}_${arch}").mck}"

    local work
    work="$(mktemp -d /tmp/mpkg.XXXXXX)"
    TMP_DIRS+=("$work")

    printf '2.0\n' > "$work/debian-binary"
    printf 'format=mck-1\npackage=%s\nversion=%s\narch=%s\n' "$pkg" "$ver" "$arch" > "$work/mpkg-meta"

    cp -a "$srcdir/control" "$work/ctrl"
    if ! grep -qi '^X-Mpkg-Format:' "$work/ctrl/control"; then
        printf 'X-Mpkg-Format: mck-1\n' >> "$work/ctrl/control"
    fi

    tar -czf "$work/control.tar.gz" -C "$work/ctrl" .

    if [[ -d "$srcdir/data" ]]; then
        tar -czf "$work/data.tar.gz" -C "$srcdir/data" .
    else
        tar --exclude='./control' -czf "$work/data.tar.gz" -C "$srcdir" .
    fi

    local abs_out
    abs_out="$(resolve_abs_path "$out")"
    rm -f "$abs_out"
    (cd "$work" && ar rcs "$abs_out" debian-binary control.tar.gz data.tar.gz mpkg-meta) || \
        die "Failed to create .mck archive: $abs_out"
    [[ -s "$abs_out" ]] || die "Output file was not created: $abs_out"
    info "Created .mck package: $abs_out"
    printf '%s\n' "$abs_out"
}

cmd_convert_deb() {
    local deb="${1:-}" out="${2:-}"
    [[ -n "$deb" ]] || die "Usage: --convert-deb <file.deb> [out.mck]"
    [[ -f "$deb" ]] || die "File not found: $deb"

    if [[ -z "$out" ]]; then
        local work deb_dir pkg ver arch
        work="$(mktemp -d /tmp/mpkg.XXXXXX)"
        TMP_DIRS+=("$work")
        unpack_pkg_archive "$deb" "$work"
        deb_dir="$(cd "$(dirname "$deb")" && pwd)"
        pkg="$(control_get "$work/control/control" "Package")"
        ver="$(control_get "$work/control/control" "Version")"
        arch="$(control_get "$work/control/control" "Architecture")"
        if [[ -n "$pkg" && -n "$ver" ]]; then
            out="${deb_dir}/$(safe_filename "${pkg}_${ver}_${arch:-all}").mck"
        else
            out="${deb_dir}/$(basename "${deb%.deb}").mck"
        fi
    fi

    local abs_out
    abs_out="$(resolve_abs_path "$out")"
    convert_deb_quiet "$deb" "$abs_out" "$(basename "$deb")" || \
        die "Failed to convert $deb -> $abs_out"
    info "Converted $(basename "$deb") -> $abs_out"
    printf '%s\n' "$abs_out"
}

cmd_info() {
    local target="$1"
    if [[ -f "$target" ]]; then
        local work
        work="$(mktmpdir)"
        unpack_pkg_archive "$target" "$work"
        cat "$work/control/control"
        return 0
    fi
    if [[ -d "${INSTALLED_DIR}/${target}" ]]; then
        cat "${INSTALLED_DIR}/${target}/control"
        return 0
    fi
    local entry
    entry="$(lookup_pkg_in_repos "$target")" || die "Package not found: $target"
    IFS="$SEP" read -r rtype rname base_url pkg ver arch filename sha deps desc <<< "$entry"
    printf 'Package: %s\nVersion: %s\nArchitecture: %s\nRepo: %s (%s)\nDepends: %s\nFilename: %s\nSHA256: %s\nDescription: %s\n' \
        "$pkg" "$ver" "$arch" "$rname" "$rtype" "$deps" "$filename" "$sha" "$desc"
}

# --- Repository Management (Pure Bash, NO awk) --------------------------------
is_known_arch() {
    case "$1" in
        amd64|i386|arm64|armhf|armel|riscv64|ppc64el|s390x|mips*|all) return 0 ;;
        *) return 1 ;;
    esac
}

repo_conf_filter_out() {
    local drop_name="$1" out_file="$2"
    : > "$out_file"
    [[ -f "$REPO_CONF" ]] || return 0
    local line_raw rt rn _rest
    while IFS= read -r line_raw || [[ -n "$line_raw" ]]; do
        IFS='|' read -r rt rn _rest <<< "$line_raw"
        if [[ "$(trim "${rn:-}")" != "$drop_name" ]]; then
            printf '%s\n' "$line_raw" >> "$out_file"
        fi
    done < "$REPO_CONF"
}

cmd_repo_list() {
    [[ -f "$REPO_CONF" ]] || return 0
    local rt rn ru rs rc ra
    while IFS='|' read -r rt rn ru rs rc ra || [[ -n "${rt:-}" ]]; do
        rt="$(trim "${rt:-}")"
        [[ -z "$rt" || "$rt" == \#* ]] && continue
        [[ -z "${rn:-}" || -z "${ru:-}" ]] && continue
        printf '%-6s %-18s %s (suite=%s comp=%s arches=%s)\n' \
            "$rt" "$rn" "$ru" "${rs:-/}" "${rc:-main}" "${ra:-}"
    done < "$REPO_CONF"
}

cmd_repo_add() {
    local rtype="${1:-}" name="${2:-}" url="${3:-}"
    shift 3 2>/dev/null || true

    [[ "$rtype" == "main" || "$rtype" == "user" ]] || die "Repo type must be 'main' or 'user'"
    [[ -n "$name" && -n "$url" ]] || \
        die "Usage: --repo-add <main|user> <name> <url> [suite] [component(s)] [arches]"

    name="$(safe_filename "$(trim "$name")")"
    url="$(trim "$url")"
    local suite="" comp="" arches=""

    if [[ "$url" == deb\ * ]]; then
        local line="${url#deb }"
        line="$(printf '%s' "$line" | sed -E 's/^\[[^]]*\][[:space:]]*//')"
        read -r url suite comp <<< "$line"
    else
        suite="${1:-}"
        shift || true
        if (( $# > 0 )); then
            local extra_comps=() extra_arches=() tok sub
            for tok in "$@"; do
                for sub in $tok; do
                    if (( ${#extra_comps[@]} > 0 )) && is_known_arch "$sub"; then
                        extra_arches+=("$sub")
                    else
                        extra_comps+=("$sub")
                    fi
                done
            done
            comp="${extra_comps[*]:-}"
            arches="${extra_arches[*]:-}"
        fi
    fi

    url="$(printf '%s' "$url" | sed -E 's#/Packages(\.(xz|gz|bz2|zst))?$##')"
    url="${url%/}"

    if [[ "$url" == */dists/* ]]; then
        local base_part="${url%%/dists/*}"
        local rest="${url#*/dists/}"
        rest="${rest#/}"
        local p1="" p2="" p3=""
        IFS='/' read -r p1 p2 p3 _ <<< "$rest"
        url="${base_part%/}"
        [[ -z "$suite" && -n "$p1" ]] && suite="$p1"
        [[ -z "$comp"  && -n "$p2" ]] && comp="$p2"
        if [[ -z "$arches" && "$p3" == binary-* ]]; then
            arches="${p3#binary-}"
        fi
    fi

    if [[ -z "$suite" ]]; then
        if [[ "$url" =~ debian\.org/debian$ || "$url" =~ /debian$ ]]; then
            suite="unstable"
            info "No suite specified for Debian URL; defaulting to 'unstable'"
        else
            suite="/"
        fi
    fi
    suite="$(trim "$suite")"
    if [[ "$suite" != "/" ]]; then
        suite="${suite#/}"
        suite="${suite%/}"
    fi

    comp="$(trim "${comp:-main}")"
    comp="${comp#/}"
    comp="${comp%/}"
    [[ -z "$comp" ]] && comp="main"

    if [[ -z "$arches" ]]; then
        arches="$(get_active_arches)"
        if [[ "$suite" != "/" ]]; then
            arches="${arches% all}"
        fi
    fi
    arches="$(trim "$arches")"

    local tmp
    tmp="$(mktmpdir)/repos.conf"
    repo_conf_filter_out "$name" "$tmp"
    printf '%s|%s|%s|%s|%s|%s\n' "$rtype" "$name" "$url" "$suite" "$comp" "$arches" >> "$tmp"
    mv -f "$tmp" "$REPO_CONF"
    chmod 0644 "$REPO_CONF"
    info "Added $rtype repo '$name' -> $url (suite=$suite comp=$comp arches=$arches)"
}

cmd_repo_rm() {
    local name="${1:-}"
    [[ -n "$name" ]] || die "Usage: --repo-rm <name>"
    name="$(safe_filename "$(trim "$name")")"
    local tmp
    tmp="$(mktmpdir)/repos.conf"
    repo_conf_filter_out "$name" "$tmp"
    mv -f "$tmp" "$REPO_CONF"
    chmod 0644 "$REPO_CONF"
    rm -f "${LISTS_DIR}"/*_"${name}"_*
    info "Removed repo '$name'"
}

cmd_repo_index() {
    local dir="${1:-.}"
    [[ -d "$dir" ]] || die "Directory not found: $dir"
    local index="$dir/Packages"
    : > "$index"

    local f work size sha rel
    while IFS= read -r -d '' f; do
        work="$(mktmpdir)"
        unpack_pkg_archive "$f" "$work"
        size="$(wc -c < "$f" | tr -d ' ')"
        sha="$(sha256_of "$f")"
        rel="${f#$dir/}"
        cat "$work/control/control" >> "$index"
        printf 'Filename: %s\nSize: %s\nSHA256: %s\n\n' "$rel" "$size" "$sha" >> "$index"
        rm -rf "$work"
    done < <(find "$dir" -maxdepth 3 -type f \( -name '*.mck' -o -name '*.deb' \) -print0 | sort -z)

    gzip -c "$index" > "$index.gz"
    chmod 0644 "$index" "$index.gz"
    info "Indexed repo at $dir (Packages & Packages.gz)"
}

cmd_repo_upload() {
    local pkgfile="${1:-}" target="${2:-}"
    [[ -f "$pkgfile" ]] || die "Package file not found: $pkgfile"
    [[ -n "$target" ]] || die "Usage: --repo-upload <file.mck|file.deb> <local_dir|http_url>"

    case "$pkgfile" in
        *.mck|*.deb) ;;
        *) die "Only .mck or .deb files can be uploaded to a user repo" ;;
    esac

    if [[ -d "$target" ]]; then
        cp -f "$pkgfile" "$target/"
        chmod 0644 "$target/$(basename "$pkgfile")"
        cmd_repo_index "$target"
        info "Uploaded $(basename "$pkgfile") to local user repo $target"
    else
        [[ -x "$MPKG_CURL" ]] || die "Private curl (${MPKG_CURL}) required for remote HTTP upload"
        local url="${target%/}/$(basename "$pkgfile")"
        "$MPKG_CURL" -fSLsS -T "$pkgfile" "$url" || die "Failed to upload to $url"
        info "Uploaded $(basename "$pkgfile") to $url"
    fi
}

cmd_repo_update() {
    local filter_type="${1:-}"
    local work raw_entries=()
    work="$(mktmpdir)"

    local active_arches
    active_arches="$(get_active_arches)"

    local rtype name url suite comp arches
    while IFS='|' read -r rtype name url suite comp arches || [[ -n "${rtype:-}" ]]; do
        rtype="$(trim "${rtype:-}")"
        [[ -z "$rtype" || "$rtype" == \#* ]] && continue
        [[ -n "$filter_type" && "$rtype" != "$filter_type" ]] && continue

        name="$(safe_filename "$(trim "${name:-repo}")")"
        url="$(trim "${url:-}")"
        url="$(printf '%s' "$url" | sed -E 's#/Packages(\.(xz|gz|bz2|zst))?$##')"
        url="${url%/}"
        [[ -z "$url" ]] && continue

        suite="$(trim "${suite:-/}")"
        comp="$(trim "${comp:-main}")"
        [[ -z "$comp" ]] && comp="main"
        arches="$(trim "${arches:-$active_arches}")"

        if [[ "$suite" == "/" || -z "$suite" ]]; then
            local dest_raw="$work/${rtype}_${name}_flat.idx"
            raw_entries+=("${rtype}|${name}|${url}|flat|${dest_raw}|${url}|${rtype}/${name}")
        else
            suite="${suite#/}"
            suite="${suite%/}"
            local c arch safe_c
            for c in $comp; do
                c="${c#/}"
                c="${c%/}"
                safe_c="$(safe_filename "$c")"
                for arch in $arches; do
                    [[ "$arch" == "all" ]] && continue
                    local dest_raw="$work/${rtype}_${name}_${safe_c}_${arch}.idx"
                    local base_idx="${url}/dists/${suite}/${c}/binary-${arch}"
                    local label="${rtype}/${name} (${suite}/${c}/${arch})"
                    raw_entries+=("${rtype}|${name}|${url}|${safe_c}_${arch}|${dest_raw}|${base_idx}|${label}")
                done
            done
        fi
    done < "$REPO_CONF"

    if (( ${#raw_entries[@]} == 0 )); then
        warn "No matching repositories configured in $REPO_CONF"
        return 0
    fi

    info "Updating ${#raw_entries[@]} repository index(es) with $JOBS parallel jobs..."

    local pids=()
    local has_wait_n=0
    if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )); then
        has_wait_n=1
    fi

    local entry rtype2 name2 url2 tag dest_raw base_idx label
    for entry in "${raw_entries[@]}"; do
        IFS='|' read -r rtype2 name2 url2 tag dest_raw base_idx label <<< "$entry"
        download_index_one "$base_idx" "$dest_raw" "$label" &
        pids+=("$!")

        if (( ${#pids[@]} >= JOBS )); then
            if (( has_wait_n == 1 )); then
                wait -n || true
                local alive=() p
                for p in "${pids[@]}"; do
                    kill -0 "$p" 2>/dev/null && alive+=("$p")
                done
                pids=("${alive[@]}")
            else
                wait "${pids[0]}" || true
                pids=("${pids[@]:1}")
            fi
        fi
    done

    local p
    for p in "${pids[@]:-}"; do
        wait "$p" || true
    done

    local out_list ok_count=0
    for entry in "${raw_entries[@]}"; do
        IFS='|' read -r rtype2 name2 url2 tag dest_raw base_idx label <<< "$entry"
        if [[ -f "$dest_raw" ]]; then
            out_list="${LISTS_DIR}/${rtype2}_${name2}_${tag}.Packages"
            if command -v xz >/dev/null 2>&1 && xz -t "$dest_raw" 2>/dev/null; then
                xz -dc "$dest_raw" > "$out_list"
            elif gzip -t "$dest_raw" 2>/dev/null; then
                gzip -dc "$dest_raw" > "$out_list"
            else
                cp -f "$dest_raw" "$out_list"
            fi
            printf '%s\n' "$url2" > "${out_list}.url"
            chmod 0644 "$out_list" "${out_list}.url"
            ok_count=$((ok_count + 1))
        fi
    done

    info "Updated $ok_count/${#raw_entries[@]} repository index(es)."
    (( ok_count > 0 ))
}

ensure_debian_lists_loaded() {
    (( _DEBIAN_AUTO_UPDATED == 1 )) && return 0
    local f
    for f in "${LISTS_DIR}/main_"*.Packages; do
        if [[ -f "$f" ]]; then
            _DEBIAN_AUTO_UPDATED=1
            return 0
        fi
    done
    if [[ -w "$LISTS_DIR" ]] && grep -Eq '^[[:space:]]*main\|' "$REPO_CONF" 2>/dev/null; then
        info "No main/Debian repo index cached yet — pulling Debian unstable indexes..."
        _DEBIAN_AUTO_UPDATED=1
        cmd_repo_update "main" || warn "Could not reach Debian repo (continuing offline)"
    else
        _DEBIAN_AUTO_UPDATED=1
    fi
}

# --- Pure-Bash + grep/sed Stanza Helpers (NO awk, fast on 60MB Debian lists) --
extract_stanza_at_line() {
    local file="$1" ln="$2"
    local start=$(( ln > 100 ? ln - 100 : 1 ))
    local end=$(( ln + 80 ))
    local target_off=$(( ln - start + 1 ))
    local cur_off=0 in_hit=0 buf="" line

    while IFS= read -r line || [[ -n "$line" ]]; do
        cur_off=$(( cur_off + 1 ))
        line="${line%$'\r'}"
        if [[ -z "$line" ]]; then
            if (( in_hit == 1 )); then
                break
            fi
            buf=""
            continue
        fi
        buf+="${line}"$'\n'
        (( cur_off == target_off )) && in_hit=1
    done < <(sed -n "${start},${end}p" "$file")

    if (( in_hit == 1 )) && [[ -n "$buf" ]]; then
        printf '%s' "$buf"
        return 0
    fi
    return 1
}

# Parses a single Debian Packages stanza into globals:
# _ST_PKG _ST_VER _ST_ARCH _ST_FILE _ST_SHA _ST_DEPS _ST_PROV _ST_DESC
parse_stanza() {
    local stanza="$1"
    _ST_PKG="" _ST_VER="" _ST_ARCH="" _ST_FILE="" _ST_SHA="" _ST_DEPS="" _ST_PROV="" _ST_DESC=""
    local cur="" line k v cont
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "$line" ]] && continue
        if [[ "$line" == " "* || "$line" == $'\t'* ]]; then
            cont="${line#"${line%%[![:space:]]*}"}"
            if [[ "$cur" == "deps" ]]; then
                _ST_DEPS+=" ${cont}"
            elif [[ "$cur" == "prov" ]]; then
                _ST_PROV+=" ${cont}"
            fi
            continue
        fi
        [[ "$line" == *:* ]] || { cur=""; continue; }
        k="${line%%:*}"
        v="${line#*:}"
        v="$(trim "$v")"
        case "${k,,}" in
            package)      _ST_PKG="$v";  cur="pkg" ;;
            version)      _ST_VER="$v";  cur="ver" ;;
            architecture) _ST_ARCH="$v"; cur="arch" ;;
            filename)     _ST_FILE="$v"; cur="file" ;;
            sha256)       _ST_SHA="$v";  cur="sha" ;;
            pre-depends|depends)
                _ST_DEPS="${_ST_DEPS:+${_ST_DEPS}, }${v}"
                cur="deps"
                ;;
            provides)
                _ST_PROV="${_ST_PROV:+${_ST_PROV}, }${v}"
                cur="prov"
                ;;
            description)  _ST_DESC="$v"; cur="desc" ;;
            *)            cur="" ;;
        esac
    done <<< "$stanza"
}

arch_matches() {
    local arch="$1" want_list="$2"
    [[ -z "$arch" ]] && return 0
    local a
    for a in $want_list; do
        [[ "$arch" == "$a" ]] && return 0
    done
    return 1
}

provides_matches() {
    local prov_str="$1" target="$2"
    [[ -z "$prov_str" ]] && return 1
    local old_ifs="$IFS" item
    IFS=','
    for item in $prov_str; do
        IFS="$old_ifs"
        item="$(printf '%s' "$item" | sed -E 's/[[:space:]]*\([^)]*\)//g; s/:.*//')"
        item="$(trim "$item")"
        if [[ "$item" == "$target" ]]; then
            return 0
        fi
        IFS=','
    done
    IFS="$old_ifs"
    return 1
}

lookup_pkg_in_repos() {
    local target="$1"
    local req_arch="${2:-}"
    local preferred_type="$REPO_FILTER"
    local active_arches
    if [[ -n "$req_arch" ]]; then
        active_arches="${req_arch} all"
    else
        active_arches="$(get_active_arches)"
    fi

    local primary_arch
    primary_arch="$(detect_primary_arch)"

    local search_types=("main" "user")
    [[ -n "$preferred_type" ]] && search_types=("$preferred_type")

    local match_mode stype ordered_files list_file fname rname base_url ln rest stanza
    for match_mode in "exact" "provides"; do
        for stype in "${search_types[@]}"; do
            ordered_files=()
            for list_file in "${LISTS_DIR}/${stype}_"*"_${primary_arch}.Packages"; do
                [[ -f "$list_file" ]] && ordered_files+=("$list_file")
            done
            for list_file in "${LISTS_DIR}/${stype}_"*.Packages; do
                [[ -f "$list_file" ]] || continue
                [[ "$list_file" == *"_${primary_arch}.Packages" ]] && continue
                ordered_files+=("$list_file")
            done

            for list_file in "${ordered_files[@]:-}"; do
                [[ -f "$list_file" ]] || continue
                fname="$(basename "$list_file" .Packages)"
                rname="${fname#${stype}_}"
                rname="${rname%_*}"
                base_url="$(cat "${list_file}.url" 2>/dev/null || true)"

                if [[ "$match_mode" == "exact" ]]; then
                    while IFS=: read -r ln rest; do
                        [[ "$ln" =~ ^[0-9]+$ ]] || continue
                        stanza="$(extract_stanza_at_line "$list_file" "$ln")" || continue
                        parse_stanza "$stanza"
                        [[ "$_ST_PKG" == "$target" ]] || continue
                        arch_matches "$_ST_ARCH" "$active_arches" || continue
                        printf '%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n' \
                            "$stype" "$SEP" "$rname" "$SEP" "$base_url" "$SEP" \
                            "$_ST_PKG" "$SEP" "$_ST_VER" "$SEP" "$_ST_ARCH" "$SEP" \
                            "$_ST_FILE" "$SEP" "$_ST_SHA" "$SEP" "$_ST_DEPS" "$SEP" "$_ST_DESC"
                        return 0
                    done < <(grep -nF "Package: ${target}" "$list_file" 2>/dev/null || true)
                else
                    while IFS=: read -r ln rest; do
                        [[ "$ln" =~ ^[0-9]+$ ]] || continue
                        case "$rest" in
                            Provides:*|provides:*|" "*|$'\t'*) ;;
                            *) continue ;;
                        esac
                        stanza="$(extract_stanza_at_line "$list_file" "$ln")" || continue
                        parse_stanza "$stanza"
                        arch_matches "$_ST_ARCH" "$active_arches" || continue
                        if provides_matches "$_ST_PROV" "$target"; then
                            printf '%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n' \
                                "$stype" "$SEP" "$rname" "$SEP" "$base_url" "$SEP" \
                                "$_ST_PKG" "$SEP" "$_ST_VER" "$SEP" "$_ST_ARCH" "$SEP" \
                                "$_ST_FILE" "$SEP" "$_ST_SHA" "$SEP" "$_ST_DEPS" "$SEP" "$_ST_DESC"
                            return 0
                        fi
                    done < <(grep -nF "$target" "$list_file" 2>/dev/null || true)
                fi
            done
        done
    done
    return 1
}

cmd_search() {
    local query="${1:-}"
    [[ -n "$query" ]] || die "Usage: --search <term>"
    local q_lc="${query,,}"
    local list_file fname stype rname ln match_line stanza
    for list_file in "${LISTS_DIR}"/*.Packages; do
        [[ -f "$list_file" ]] || continue
        fname="$(basename "$list_file" .Packages)"
        stype="${fname%%_*}"
        rname="${fname#${stype}_}"
        rname="${rname%_*}"
        declare -A _seen=()
        while IFS=: read -r ln match_line; do
            [[ "$ln" =~ ^[0-9]+$ ]] || continue
            case "$match_line" in
                Package:*|package:*|Description:*|description:*) ;;
                *) continue ;;
            esac
            stanza="$(extract_stanza_at_line "$list_file" "$ln")" || continue
            parse_stanza "$stanza"
            if [[ -n "$_ST_PKG" && -z "${_seen[$_ST_PKG]:-}" ]]; then
                if [[ "${_ST_PKG,,}" == *"$q_lc"* || "${_ST_DESC,,}" == *"$q_lc"* ]]; then
                    _seen["$_ST_PKG"]=1
                    printf '[%s/%s] %s %s (%s) - %s\n' "$stype" "$rname" "$_ST_PKG" "$_ST_VER" "$_ST_ARCH" "$_ST_DESC"
                fi
            fi
        done < <(grep -inFm 500 "$query" "$list_file" 2>/dev/null || true)
    done
}

cmd_list_installed() {
    local d pkg ver arch
    for d in "${INSTALLED_DIR}"/*; do
        [[ -d "$d" ]] || continue
        pkg="$(basename "$d")"
        ver="$(control_get "$d/control" "Version")"
        arch="$(control_get "$d/control" "Architecture")"
        printf '%-28s %-20s %s\n' "$pkg" "$ver" "${arch:-all}"
    done
}

# --- Dependency Resolution (pulls from Debian unstable + user repos) ----------
declare -A _VISITED=()
_INSTALL_ORDER=()
_DOWNLOAD_QUEUE=()

resolve_dep_string() {
    local dep_str="$1"
    [[ -n "$dep_str" ]] || return 0

    local old_ifs="$IFS" dep alt alt_trimmed raw_pkg req_arch
    IFS=','
    for dep in $dep_str; do
        IFS="$old_ifs"
        local chosen_pkg="" chosen_arch="" first_pkg="" first_arch=""
        IFS='|'
        for alt in $dep; do
            IFS="$old_ifs"
            alt_trimmed="$(printf '%s' "$alt" | sed -E 's/[[:space:]]*\([^)]*\)//g; s/^[[:space:]]+//; s/[[:space:]]+$//')"
            [[ -z "$alt_trimmed" ]] && { IFS='|'; continue; }
            raw_pkg="$alt_trimmed"
            req_arch=""
            if [[ "$alt_trimmed" == *:* ]]; then
                req_arch="${alt_trimmed#*:}"
                raw_pkg="${alt_trimmed%%:*}"
                [[ "$req_arch" == "any" || "$req_arch" == "native" ]] && req_arch=""
            fi
            if [[ -z "$first_pkg" ]]; then
                first_pkg="$raw_pkg"
                first_arch="$req_arch"
            fi
            if [[ -d "${INSTALLED_DIR}/${raw_pkg}" ]]; then
                chosen_pkg="$raw_pkg"
                chosen_arch="$req_arch"
                break
            fi
            IFS='|'
        done
        IFS="$old_ifs"

        if [[ -z "$chosen_pkg" ]]; then
            chosen_pkg="$first_pkg"
            chosen_arch="$first_arch"
        fi
        if [[ -n "$chosen_pkg" ]]; then
            resolve_deps_recursive "$chosen_pkg" "$chosen_arch"
        fi
        IFS=','
    done
    IFS="$old_ifs"
}

resolve_deps_recursive() {
    local pkg="$1"
    local req_arch="${2:-}"
    local key="${pkg}${req_arch:+:$req_arch}"
    [[ -n "${_VISITED[$key]:-}" ]] && return 0
    _VISITED["$key"]=1

    if [[ -d "${INSTALLED_DIR}/${pkg}" ]]; then
        return 0
    fi

    local entry
    if ! entry="$(lookup_pkg_in_repos "$pkg" "$req_arch")"; then
        ensure_debian_lists_loaded
        if ! entry="$(lookup_pkg_in_repos "$pkg" "$req_arch")"; then
            warn "Dependency '$key' not found in Debian/configured repos (skipping)"
            return 0
        fi
    fi

    local rtype rname base_url pname ver arch filename sha deps desc
    IFS="$SEP" read -r rtype rname base_url pname ver arch filename sha deps desc <<< "$entry"

    _VISITED["${pname}"]=1
    if [[ -d "${INSTALLED_DIR}/${pname}" ]]; then
        return 0
    fi

    if (( RESOLVE_DEPS == 1 )) && [[ -n "$deps" ]]; then
        resolve_dep_string "$deps"
    fi

    local cache_file="${CACHE_DIR}/$(safe_filename "${pname}_${ver}_${arch}").mck"
    local dl_url="${base_url%/}/${filename#/}"

    if [[ ! -f "$cache_file" ]]; then
        _DOWNLOAD_QUEUE+=("${dl_url}|${cache_file}|${sha}")
    fi
    _INSTALL_ORDER+=("${cache_file}")
}

resolve_local_file_deps() {
    local pkgfile="$1"
    local work
    work="$(mktmpdir)"
    unpack_pkg_archive "$pkgfile" "$work"
    local ctrl="$work/control/control"
    local local_pkg predeps deps all_deps
    local_pkg="$(control_get "$ctrl" "Package")"
    [[ -n "$local_pkg" ]] && _VISITED["$local_pkg"]=1

    predeps="$(control_get "$ctrl" "Pre-Depends")"
    deps="$(control_get "$ctrl" "Depends")"
    all_deps=""
    [[ -n "$predeps" ]] && all_deps="$predeps"
    if [[ -n "$deps" ]]; then
        all_deps="${all_deps:+$all_deps, }$deps"
    fi
    if [[ -n "$all_deps" ]]; then
        info "Resolving dependencies for $(basename "$pkgfile")..."
        resolve_dep_string "$all_deps"
    fi
}

# --- Binary Install Engine (-b, always runs from .mck) ------------------------
run_maintainer_script() {
    local script="$1" action="$2"
    [[ -f "$script" ]] || return 0
    chmod +x "$script" 2>/dev/null || true
    MPKG_INSTALL_DIR="$INSTALL_DIR" bash "$script" "$action" || warn "Script $script exited with error"
}

install_archive_file() {
    local pkgfile="$1"
    [[ -f "$pkgfile" ]] || die "Package file not found: $pkgfile"

    local magic
    magic="$(head -c 7 "$pkgfile" 2>/dev/null || true)"
    [[ "$magic" == "!<arch>" ]] || die "Not a valid .deb/.mck archive: $pkgfile"

    if [[ "$pkgfile" == *.[dD][eE][bB] ]] || ! ar t "$pkgfile" 2>/dev/null | grep -qx 'mpkg-meta'; then
        local orig_base conv_mck conv_work
        orig_base="$(basename "$pkgfile")"
        conv_work="$(mktmpdir)"
        conv_mck="${CACHE_DIR}/$(safe_filename "${orig_base%.*}").mck"
        if [[ ! -w "$CACHE_DIR" ]]; then
            conv_mck="${conv_work}/$(safe_filename "${orig_base%.*}").mck"
        fi
        info "Converting .deb -> .mck before install: $orig_base"
        convert_deb_quiet "$pkgfile" "$conv_mck" "$orig_base" || \
            die "Failed to convert $pkgfile to .mck"
        pkgfile="$conv_mck"
    fi

    local work
    work="$(mktmpdir)"
    unpack_pkg_archive "$pkgfile" "$work"

    local pkg ver arch
    pkg="$(control_get "$work/control/control" "Package")"
    ver="$(control_get "$work/control/control" "Version")"
    arch="$(control_get "$work/control/control" "Architecture")"
    [[ -n "$pkg" ]] || die "Package control file missing Package name"

    local data_tar
    data_tar="$(find "$work" -maxdepth 1 -name 'data.tar*' | head -n1)"

    local pkg_db="${INSTALLED_DIR}/${pkg}"
    local is_upgrade=0
    [[ -d "$pkg_db" ]] && is_upgrade=1

    if (( is_upgrade == 1 )); then
        run_maintainer_script "$work/control/preinst" "upgrade"
    else
        run_maintainer_script "$work/control/preinst" "install"
    fi

    local raw_list="$work/filelist.raw"
    list_tar "$data_tar" > "$raw_list"

    info "Installing $pkg ($ver) [${arch:-all}] from .mck -> $INSTALL_DIR"
    extract_tar "$data_tar" "$INSTALL_DIR"

    rm -rf "$pkg_db"
    mkdir -p "$pkg_db"
    cp -f "$work/control/control" "$pkg_db/control"

    local s
    for s in conffiles prerm postrm; do
        [[ -f "$work/control/$s" ]] && cp -f "$work/control/$s" "$pkg_db/$s"
    done

    : > "$pkg_db/files"
    local fentry
    while IFS= read -r fentry || [[ -n "$fentry" ]]; do
        fentry="${fentry#./}"
        [[ -z "$fentry" || "$fentry" == "." ]] && continue
        printf '/%s\n' "$fentry" >> "$pkg_db/files"
    done < "$raw_list"

    printf '%s\n' "$pkgfile" > "$pkg_db/source_archive"
    date -u '+%Y-%m-%dT%H:%M:%SZ' > "$pkg_db/installed_at"
    chmod 0755 "$pkg_db"
    chmod 0644 "$pkg_db/control" "$pkg_db/files" "$pkg_db/source_archive" "$pkg_db/installed_at"

    run_maintainer_script "$work/control/postinst" "configure"
    info "Installed $pkg $ver"
}

cmd_binary_install() {
    (( $# > 0 )) || die "Usage: -b <pkg|file.deb|file.mck>..."
    _VISITED=()
    _INSTALL_ORDER=()
    _DOWNLOAD_QUEUE=()

    local local_files=()
    local target
    for target in "$@"; do
        if [[ -f "$target" ]]; then
            (( RESOLVE_DEPS == 1 )) && resolve_local_file_deps "$target"
            local_files+=("$target")
        else
            local saved_filter="$REPO_FILTER"
            if [[ "$target" == main:* ]]; then
                REPO_FILTER="main"; target="${target#main:}"
            elif [[ "$target" == user:* ]]; then
                REPO_FILTER="user"; target="${target#user:}"
            fi
            resolve_deps_recursive "$target"
            REPO_FILTER="$saved_filter"
        fi
    done

    if (( ${#_DOWNLOAD_QUEUE[@]} > 0 )); then
        info "Downloading ${#_DOWNLOAD_QUEUE[@]} package(s) in parallel (jobs=$JOBS)..."
        printf '%s\n' "${_DOWNLOAD_QUEUE[@]}" | parallel_download || die "One or more downloads failed"
    fi

    local f
    for f in "${_INSTALL_ORDER[@]:-}" "${local_files[@]:-}"; do
        [[ -n "$f" ]] && install_archive_file "$f"
    done
}

# --- Source Compile Engine (-s, Simple No-Dependency Bash Script) -------------
cmd_source_compile() {
    (( $# > 0 )) || die "Usage: -s <pkg|script.mckbuild|src.tar.*|src_dir>..."
    local target
    for target in "$@"; do
        local work build_root stage_dir pkgname pkgver pkgarch
        work="$(mktmpdir)"
        build_root="$work/src"
        stage_dir="$work/pkg"
        mkdir -p "$build_root" "$stage_dir/control" "$stage_dir/data"

        local prefix="/usr/local"
        [[ "$INSTALL_DIR" != "/" ]] && prefix="/usr"

        if [[ -f "$target" && ( "$target" == *.mckbuild || "$target" == *.sh ) ]]; then
            info "Running build script: $target"
            # shellcheck disable=SC1090
            source "$target"
            pkgname="${PKGNAME:-$(basename "${target%.*}")}"
            pkgver="${PKGVER:-1.0.0}"
            pkgarch="${PKGARCH:-$(detect_primary_arch)}"
            if declare -F build >/dev/null 2>&1; then
                SRCDIR="$build_root" PKGDIR="$stage_dir/data" PREFIX="$prefix" \
                    MULTILIB="$MULTILIB" JOBS="$JOBS" build
            fi
            if declare -F package >/dev/null 2>&1; then
                SRCDIR="$build_root" PKGDIR="$stage_dir/data" PREFIX="$prefix" \
                    MULTILIB="$MULTILIB" JOBS="$JOBS" package
            fi
        elif [[ -d "$target" || ( -f "$target" && "$target" == *.tar* ) ]]; then
            if [[ -d "$target" ]]; then
                cp -a "$target"/. "$build_root/"
                pkgname="$(basename "$(cd "$target" && pwd)")"
                pkgver="1.0.0"
            else
                info "Extracting source tarball: $target"
                tar -xf "$target" -C "$build_root"
                local first_dir
                first_dir="$(find "$build_root" -mindepth 1 -maxdepth 1 -type d | head -n1)"
                if [[ -n "$first_dir" && "$(find "$build_root" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]]; then
                    build_root="$first_dir"
                fi
                pkgname="$(basename "$target" | sed -E 's/\.tar(\.(gz|xz|bz2|zst))?$//')"
                pkgver="source"
            fi
            pkgarch="$(detect_primary_arch)"

            info "Compiling $pkgname (multilib=$MULTILIB, jobs=$JOBS)..."
            local cflags="-O2"
            (( MULTILIB == 1 )) && export MPKG_MULTILIB=1 || export MPKG_MULTILIB=0

            (
                cd "$build_root"
                if [[ -x ./configure ]]; then
                    CFLAGS="$cflags" ./configure --prefix="$prefix"
                    make -j"$JOBS"
                    make DESTDIR="$stage_dir/data" install
                elif [[ -f ./CMakeLists.txt ]]; then
                    command -v cmake >/dev/null 2>&1 || die "cmake required to compile $target"
                    cmake -B build -DCMAKE_INSTALL_PREFIX="$prefix"
                    cmake --build build -j"$JOBS"
                    DESTDIR="$stage_dir/data" cmake --install build
                elif [[ -f ./Makefile || -f ./makefile ]]; then
                    make -j"$JOBS" PREFIX="$prefix"
                    make DESTDIR="$stage_dir/data" PREFIX="$prefix" install
                else
                    die "No configure script, CMakeLists.txt, or Makefile found in $build_root"
                fi
            )
        else
            local entry
            entry="$(lookup_pkg_in_repos "$target")" || die "Source target not found locally or in repos: $target"
            local rtype rname base_url pname ver arch filename sha deps desc
            IFS="$SEP" read -r rtype rname base_url pname ver arch filename sha deps desc <<< "$entry"
            local script_url="${base_url%/}/sources/${pname}.mckbuild"
            local local_script="$work/${pname}.mckbuild"
            info "Fetching build script: $script_url"
            download_one "$script_url" "$local_script" || \
                die "No .mckbuild recipe found for '$target' at $script_url"
            cmd_source_compile "$local_script"
            continue
        fi

        cat > "$stage_dir/control/control" <<EOF
Package: ${pkgname}
Version: ${pkgver}
Architecture: ${pkgarch}
Maintainer: mpkg-source-builder
Description: Built from source by mpkg (-s)
X-Mpkg-Format: mck-1
X-Mpkg-Multilib: ${MULTILIB}
EOF
        local out_mck="${CACHE_DIR}/$(safe_filename "${pkgname}_${pkgver}_${pkgarch}").mck"
        cmd_pack_mck "$stage_dir" "$out_mck" >/dev/null
        install_archive_file "$out_mck"
    done
}

# --- Remove (-r) & Purge (-R) -------------------------------------------------
is_protected_dir() {
    local d="$1"
    case "$d" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/usr/bin|/usr/lib|/usr/local|/usr/share|/var|/var/lib|/var/cache|"$INSTALL_DIR")
            return 0 ;;
        *) return 1 ;;
    esac
}

remove_package() {
    local pkg="$1" purge="$2"
    local pkg_db="${INSTALLED_DIR}/${pkg}"
    [[ -d "$pkg_db" ]] || { warn "Package not installed: $pkg"; return 0; }

    local action="remove"
    (( purge == 1 )) && action="purge"
    info "${action^}ing $pkg..."

    run_maintainer_script "$pkg_db/prerm" "$action"

    declare -A conffiles=()
    if (( purge == 0 )) && [[ -f "$pkg_db/conffiles" ]]; then
        local cf
        while IFS= read -r cf; do
            [[ -n "$cf" ]] && conffiles["$cf"]=1
        done < "$pkg_db/conffiles"
    fi

    local prefix=""
    [[ "$INSTALL_DIR" != "/" ]] && prefix="$INSTALL_DIR"

    local dirs_to_check=()
    local rel full
    while IFS= read -r rel; do
        [[ -z "$rel" ]] && continue
        if (( purge == 0 )) && [[ -n "${conffiles[$rel]:-}" ]]; then
            info "Keeping config file: $rel"
            continue
        fi
        full="${prefix}${rel}"
        if [[ -L "$full" || -f "$full" ]]; then
            rm -f "$full"
        elif [[ -d "$full" ]]; then
            dirs_to_check+=("${full%/}")
        fi
    done < <(sort -r "$pkg_db/files")

    local d
    for d in "${dirs_to_check[@]:-}"; do
        [[ -d "$d" ]] || continue
        is_protected_dir "$d" && continue
        rmdir "$d" 2>/dev/null || true
    done

    run_maintainer_script "$pkg_db/postrm" "$action"

    if (( purge == 1 )); then
        rm -rf "$pkg_db"
        info "Purged $pkg"
    else
        if [[ -f "$pkg_db/conffiles" ]]; then
            rm -f "$pkg_db/files"
            info "Removed $pkg (config files retained; use -R to purge)"
        else
            rm -rf "$pkg_db"
            info "Removed $pkg"
        fi
    fi
}

cmd_remove() {
    (( $# > 0 )) || die "Usage: -r <pkg>..."
    local pkg
    for pkg in "$@"; do remove_package "$pkg" 0; done
}

cmd_purge() {
    (( $# > 0 )) || die "Usage: -R <pkg>..."
    local pkg
    for pkg in "$@"; do remove_package "$pkg" 1; done
}

# --- Package/System Update (-U) -----------------------------------------------
cmd_upgrade() {
    local check_pkgs=()
    if (( $# > 0 )); then
        check_pkgs=("$@")
    else
        local d
        for d in "${INSTALLED_DIR}"/*; do
            [[ -d "$d" ]] && check_pkgs+=("$(basename "$d")")
        done
    fi

    local to_upgrade=()
    local pkg inst_ver entry rtype rname base_url pname repo_ver arch filename sha deps desc
    for pkg in "${check_pkgs[@]:-}"; do
        [[ -d "${INSTALLED_DIR}/${pkg}" ]] || continue
        inst_ver="$(control_get "${INSTALLED_DIR}/${pkg}/control" "Version")"
        entry="$(lookup_pkg_in_repos "$pkg" || true)"
        [[ -z "$entry" ]] && continue
        IFS="$SEP" read -r rtype rname base_url pname repo_ver arch filename sha deps desc <<< "$entry"
        if ver_gt "$repo_ver" "$inst_ver"; then
            info "Update available: $pkg ($inst_ver -> $repo_ver)"
            to_upgrade+=("$pkg")
        fi
    done

    if (( ${#to_upgrade[@]} == 0 )); then
        info "System is up to date."
        return 0
    fi

    _VISITED=()
    _INSTALL_ORDER=()
    _DOWNLOAD_QUEUE=()

    local p
    for p in "${to_upgrade[@]}"; do
        entry="$(lookup_pkg_in_repos "$p")"
        IFS="$SEP" read -r rtype rname base_url pname repo_ver arch filename sha deps desc <<< "$entry"
        local cache_file="${CACHE_DIR}/$(safe_filename "${pname}_${repo_ver}_${arch}").mck"
        local dl_url="${base_url%/}/${filename#/}"
        [[ -f "$cache_file" ]] || _DOWNLOAD_QUEUE+=("${dl_url}|${cache_file}|${sha}")
        _INSTALL_ORDER+=("$cache_file")
    done

    if (( ${#_DOWNLOAD_QUEUE[@]} > 0 )); then
        printf '%s\n' "${_DOWNLOAD_QUEUE[@]}" | parallel_download || die "Upgrade download failed"
    fi

    local f
    for f in "${_INSTALL_ORDER[@]}"; do
        install_archive_file "$f"
    done
    info "Upgraded ${#to_upgrade[@]} package(s)."
}

# --- PackageKit Spawn Backend Bridge (GNOME Software / Discover) --------------
cmd_pk_spawn() {
    local subcmd="${1:-}"
    shift || true
    case "$subcmd" in
        refresh-cache)
            printf 'percentage\t0\n'
            cmd_repo_update >/dev/null 2>&1
            printf 'percentage\t100\n'
            printf 'finished\n'
            ;;
        resolve)
            local pkg="$1"
            if [[ -d "${INSTALLED_DIR}/${pkg}" ]]; then
                local v a d
                v="$(control_get "${INSTALLED_DIR}/${pkg}/control" "Version")"
                a="$(control_get "${INSTALLED_DIR}/${pkg}/control" "Architecture")"
                d="$(control_get "${INSTALLED_DIR}/${pkg}/control" "Description")"
                printf 'package\tinstalled\t%s;%s;%s;installed\t%s\n' "$pkg" "$v" "${a:-all}" "$d"
            fi
            local entry
            if entry="$(lookup_pkg_in_repos "$pkg")"; then
                IFS="$SEP" read -r rt rn bu pn pv pa pf ps pd pdesc <<< "$entry"
                printf 'package\tavailable\t%s;%s;%s;%s\t%s\n' "$pn" "$pv" "$pa" "$rn" "$pdesc"
            fi
            printf 'finished\n'
            ;;
        search-name)
            local query="$1"
            cmd_search "$query" | while IFS= read -r line; do
                printf 'package\tavailable\t%s\n' "$line"
            done
            printf 'finished\n'
            ;;
        get-updates)
            local d pkg inst_ver entry rt rn bu pn pv pa pf ps pd pdesc
            for d in "${INSTALLED_DIR}"/*; do
                [[ -d "$d" ]] || continue
                pkg="$(basename "$d")"
                inst_ver="$(control_get "$d/control" "Version")"
                entry="$(lookup_pkg_in_repos "$pkg" || true)"
                [[ -z "$entry" ]] && continue
                IFS="$SEP" read -r rt rn bu pn pv pa pf ps pd pdesc <<< "$entry"
                if ver_gt "$pv" "$inst_ver"; then
                    printf 'package\tnormal\t%s;%s;%s;%s\t%s\n' "$pn" "$pv" "$pa" "$rn" "$pdesc"
                fi
            done
            printf 'finished\n'
            ;;
        install-packages)
            local id pkg
            for id in "$@"; do
                pkg="${id%%;*}"
                cmd_binary_install "$pkg" >/dev/null 2>&1
            done
            printf 'finished\n'
            ;;
        install-files)
            cmd_binary_install "$@" >/dev/null 2>&1
            printf 'finished\n'
            ;;
        remove-packages)
            local id pkg
            for id in "$@"; do
                pkg="${id%%;*}"
                cmd_remove "$pkg" >/dev/null 2>&1
            done
            printf 'finished\n'
            ;;
        update-packages)
            local pkgs=() id
            for id in "$@"; do pkgs+=("${id%%;*}"); done
            cmd_upgrade "${pkgs[@]}" >/dev/null 2>&1
            printf 'finished\n'
            ;;
        get-details)
            local pkg="${1%%;*}"
            local info_txt
            info_txt="$(cmd_info "$pkg" | tr '\n' ' ')"
            printf 'details\t%s\tunknown\tunknown\t%s\t\t0\n' "$pkg" "$info_txt"
            printf 'finished\n'
            ;;
        *)
            printf 'error\tinternal-error\tUnsupported PackageKit command: %s\n' "$subcmd"
            printf 'finished\n'
            ;;
    esac
}

# --- Usage --------------------------------------------------------------------
usage() {
    cat <<EOF
mpkg v${VERSION} - Standalone pure-Bash package manager
(Zero awk/python3; uses private ${MPKG_BIN_DIR}/{curl,wget})

Usage:
  mpkg -b <pkg|file.deb|file.mck>...   Binary install (converts .deb -> .mck, pulls Debian unstable deps)
  mpkg -s <pkg|script|tarball|dir>...  Source compile (no-dep bash build)
  mpkg -r <pkg>...                     Remove package (keep config files)
  mpkg -R <pkg>...                     Purge package (remove everything)
  mpkg -u [main|user]                  Update repository indexes (APT-compat)
  mpkg -U [pkg...]                     Update package(s) or full system

Options:
  --install-dir=/dir                   Install into custom root dir (default: /)
  --no-multilib                        Disable multilib (enabled by default)
  --no-deps                            Skip automatic dependency resolution
  --repo=<main|user>                   Restrict lookup to main or user repo
  -j <N>                               Parallel download jobs (default: 4)

Repository & Package Format Tools:
  --repo-list                          List configured main & user repos
  --repo-add <main|user> <name> <url> [suite] [component(s)] [arches]
  --repo-rm <name>                     Remove a repository
  --repo-index <dir>                   Build APT-compatible Packages index
  --repo-upload <file> <dir|http_url>  Upload .mck/.deb to a user repo
  --pack <dir> [out.mck]               Pack directory (with control/) into .mck
  --convert-deb <in.deb> [out.mck]     Convert .deb archive to .mck
  --info <pkg|file.deb|file.mck>       Show package control metadata
  --search <query>                     Search available packages
  --list                               List installed packages
  --pk-spawn <cmd> [args...]           PackageKit spawned backend interface
  -h, --help                           Show this help message
EOF
}

# --- Argument Parsing ---------------------------------------------------------
main() {
    (( $# == 0 )) && { usage; exit 0; }

    while (( $# > 0 )); do
        case "$1" in
            -b) ACTION="binary"; shift ;;
            -s) ACTION="source"; shift ;;
            -r) ACTION="remove"; shift ;;
            -R) ACTION="purge"; shift ;;
            -u) ACTION="update"; shift ;;
            -U) ACTION="upgrade"; shift ;;
            -j)
                shift
                [[ -n "${1:-}" && "$1" =~ ^[0-9]+$ ]] || die "-j requires a positive integer"
                JOBS="$1"; shift ;;
            --install-dir=*)
                INSTALL_DIR="${1#--install-dir=}"; shift ;;
            --install-dir)
                shift; [[ -n "${1:-}" ]] || die "--install-dir requires a path"
                INSTALL_DIR="$1"; shift ;;
            --no-multilib)
                MULTILIB=0; shift ;;
            --no-deps)
                RESOLVE_DEPS=0; shift ;;
            --repo=*)
                REPO_FILTER="${1#--repo=}"; shift ;;
            --repo-list)    ACTION="repo-list"; shift ;;
            --repo-add)     ACTION="repo-add"; shift ;;
            --repo-rm)      ACTION="repo-rm"; shift ;;
            --repo-index)   ACTION="repo-index"; shift ;;
            --repo-upload)  ACTION="repo-upload"; shift ;;
            --pack)         ACTION="pack"; shift ;;
            --convert-deb)  ACTION="convert-deb"; shift ;;
            --info)         ACTION="info"; shift ;;
            --search)       ACTION="search"; shift ;;
            --list)         ACTION="list"; shift ;;
            --pk-spawn)     ACTION="pk-spawn"; shift; TARGETS=("$@"); break ;;
            -h|--help)      usage; exit 0 ;;
            --)             shift; TARGETS+=("$@"); break ;;
            -*)             die "Unknown option: $1 (see --help)" ;;
            *)              TARGETS+=("$1"); shift ;;
        esac
    done

    [[ -n "$ACTION" ]] || die "No action specified (see --help)"

    check_tools
    init_paths

    case "$ACTION" in
        binary)      cmd_binary_install "${TARGETS[@]}" ;;
        source)      cmd_source_compile "${TARGETS[@]}" ;;
        remove)      cmd_remove "${TARGETS[@]}" ;;
        purge)       cmd_purge "${TARGETS[@]}" ;;
        update)      cmd_repo_update "${TARGETS[0]:-}" ;;
        upgrade)     cmd_upgrade "${TARGETS[@]}" ;;
        repo-list)   cmd_repo_list ;;
        repo-add)    cmd_repo_add "${TARGETS[@]}" ;;
        repo-rm)     cmd_repo_rm "${TARGETS[@]}" ;;
        repo-index)  cmd_repo_index "${TARGETS[@]}" ;;
        repo-upload) cmd_repo_upload "${TARGETS[@]}" ;;
        pack)        cmd_pack_mck "${TARGETS[@]}" ;;
        convert-deb) cmd_convert_deb "${TARGETS[@]}" ;;
        info)        cmd_info "${TARGETS[@]}" ;;
        search)      cmd_search "${TARGETS[@]}" ;;
        list)        cmd_list_installed ;;
        pk-spawn)    cmd_pk_spawn "${TARGETS[@]}" ;;
    esac
}

main "$@"
__MPKG_SCRIPT__
chown root:root "$BIN_PATH"
chmod 0755 "$BIN_PATH"

bash -n "$BIN_PATH" || die "Syntax verification failed for $BIN_PATH"

# --- Install Example .mckbuild Recipe -----------------------------------------
info "Installing example recipe -> ${EXAMPLE_DIR}/hello.mckbuild"
cat > "${EXAMPLE_DIR}/hello.mckbuild" <<'__EXAMPLE_EOF__'
PKGNAME="hello"
PKGVER="1.0.0"
PKGARCH="all"

build() {
    mkdir -p "$SRCDIR"
    cat > "$SRCDIR/hello.sh" <<'EOF'
#!/usr/bin/env bash
echo "Hello from mpkg!"
EOF
}

package() {
    install -Dm755 "$SRCDIR/hello.sh" "$PKGDIR$PREFIX/bin/hello"
}
__EXAMPLE_EOF__
chmod 0644 "${EXAMPLE_DIR}/hello.mckbuild"

# --- System Repo Config (Debian unstable / sid by default) --------------------
if [[ ! -f "${ETC_DIR}/repos.conf" ]]; then
    info "Creating system config -> ${ETC_DIR}/repos.conf"
    cat > "${ETC_DIR}/repos.conf" <<EOF
# mpkg system repository configuration
# Format: type|name|url|suite|component(s)|arches
#   type: main (maintainer / Debian) or user (user uploads)
#   Note: Debian unstable (sid) does not use -updates or -security suites.
EOF
    if (( ENABLE_DEBIAN == 1 )); then
        printf 'main|debian-unstable|http://deb.debian.org/debian|unstable|main|%s\n' "$DEBIAN_ARCHES" >> "${ETC_DIR}/repos.conf"
    fi
    if (( CREATE_USER_REPO == 1 )); then
        printf 'user|local-user|file://%s|/|main|%s all\n' "$USER_REPO_DIR" "$DEBIAN_ARCHES" >> "${ETC_DIR}/repos.conf"
    fi
    chmod 0644 "${ETC_DIR}/repos.conf"
elif (( ENABLE_DEBIAN == 1 )); then
    if grep -Eq '^main\|debian-(main|updates|security)\|.*\|(stable|stable-updates|stable-security)\|' "${ETC_DIR}/repos.conf"; then
        info "Migrating old default Debian stable repos -> Debian unstable (sid)"
        tmp_conf="$(mktemp)"
        grep -Ev '^main\|debian-(main|updates|security)\|.*\|(stable|stable-updates|stable-security)\|' "${ETC_DIR}/repos.conf" > "$tmp_conf" || true
        if ! grep -Eq '^main\|debian-unstable\|' "$tmp_conf"; then
            printf 'main|debian-unstable|http://deb.debian.org/debian|unstable|main|%s\n' "$DEBIAN_ARCHES" >> "$tmp_conf"
        fi
        mv -f "$tmp_conf" "${ETC_DIR}/repos.conf"
        chmod 0644 "${ETC_DIR}/repos.conf"
        rm -f "${DB_DIR}/lists"/main_debian-main_* "${DB_DIR}/lists"/main_debian-updates_* "${DB_DIR}/lists"/main_debian-security_*
    elif ! grep -Eq '^[[:space:]]*main\|' "${ETC_DIR}/repos.conf"; then
        info "Enabling Debian unstable (sid) repo in ${ETC_DIR}/repos.conf"
        printf '\nmain|debian-unstable|http://deb.debian.org/debian|unstable|main|%s\n' "$DEBIAN_ARCHES" >> "${ETC_DIR}/repos.conf"
        chmod 0644 "${ETC_DIR}/repos.conf"
    else
        info "Keeping existing ${ETC_DIR}/repos.conf"
    fi
fi

# --- Initialize Local User Repo -----------------------------------------------
if (( CREATE_USER_REPO == 1 )); then
    info "Initializing local user repo -> ${USER_REPO_DIR}"
    "$BIN_PATH" --repo-index "$USER_REPO_DIR" >/dev/null
fi

# --- Install System-Wide Bash Completion --------------------------------------
info "Installing Bash completion -> ${COMPLETION_PATH}"
cat > "$COMPLETION_PATH" <<'__COMPLETION_EOF__'
_mpkg_completions() {
    local cur prev opts installed
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"

    opts="-b -s -r -R -u -U -j --install-dir= --no-multilib --no-deps --repo= \
          --repo-list --repo-add --repo-rm --repo-index --repo-upload \
          --pack --convert-deb --info --search --list --pk-spawn -h --help"

    case "$prev" in
        -r|-R|--info)
            if [[ -d /var/lib/mpkg/installed ]]; then
                installed="$(ls -1 /var/lib/mpkg/installed 2>/dev/null || true)"
                COMPREPLY=( $(compgen -W "$installed" -- "$cur") )
                return 0
            fi
            ;;
        -u|--repo-add)
            COMPREPLY=( $(compgen -W "main user" -- "$cur") )
            return 0
            ;;
        --install-dir|--repo-index|--repo-upload|--pack|--convert-deb|-b|-s)
            COMPREPLY=( $(compgen -f -- "$cur") )
            return 0
            ;;
    esac

    if [[ "$cur" == -* ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
    fi
}
complete -F _mpkg_completions mpkg
__COMPLETION_EOF__
chmod 0644 "$COMPLETION_PATH"

# --- Install System Man Page --------------------------------------------------
info "Installing man page -> ${MAN_PATH}"
gzip -c > "$MAN_PATH" <<'__MAN_EOF__'
.TH MPKG 1 "2027" "mpkg 1.5.0" "System Commands"
.SH NAME
mpkg \- standalone pure\-Bash package management system
.SH SYNOPSIS
.B mpkg
[\fIOPTIONS\fR] [\fITARGETS\fR...]
.SH DESCRIPTION
.B mpkg
is a standalone package manager written in pure Bash with no dependency on
apt, dpkg, rpm, pacman, awk, python3, or host curl/wget. It bundles its own
private \fBcurl\fR and \fBwget\fR inside \fI/usr/lib/mpkg/bin/\fR, defaults
to Debian \fBunstable\fR (\fBsid\fR) for APT\-compatible dependency resolution,
converts every downloaded or local \fB.deb\fR archive into \fB.mck\fR before
running it, supports parallel downloads, multilib by default, simple Bash
source build recipes, custom install roots, and PackageKit spawned backend
integration.
.SH OPTIONS
.TP
.B \-b \fIpkg|file.deb|file.mck\fR...
Binary install with parallel downloads, automatic Debian unstable dependency pulling, and \fB.deb\fR to \fB.mck\fR conversion.
.TP
.B \-s \fIpkg|script.mckbuild|tarball|dir\fR...
Source compile using a simple no\-dependency Bash build script.
.TP
.B \-r \fIpkg\fR...
Remove package while preserving config files.
.TP
.B \-R \fIpkg\fR...
Purge package including config files and metadata.
.TP
.B \-u [\fImain|user\fR]
Update repository indexes in parallel (tries Packages.xz, Packages.gz, Packages).
.TP
.B \-U [\fIpkg\fR...]
Upgrade specified package(s) or all outdated installed packages.
.TP
.B \-\-repo\-add \fI<main|user> <name> <url> [suite] [component(s)] [arches]\fR
Add a repository (supports base URLs, full /dists/... URLs, and APT "deb ..." lines).
.TP
.B \-\-install\-dir=\fI/dir\fR
Install into a custom root directory (default: /).
.TP
.B \-\-no\-multilib
Disable default multilib architecture support.
.TP
.B \-\-no\-deps
Skip automatic dependency resolution.
.TP
.B \-j \fIN\fR
Set parallel download worker count (default: 4).
.TP
.B \-\-convert\-deb \fIin.deb\fR [\fIout.mck\fR]
Convert a \fB.deb\fR archive into \fB.mck\fR (defaults to the same directory as \fIin.deb\fR).
.SH FILES
.TP
.I /usr/lib/mpkg/bin/curl
Private isolated curl binary used exclusively by mpkg.
.TP
.I /usr/lib/mpkg/bin/wget
Private isolated wget binary used exclusively by mpkg.
.TP
.I /etc/mpkg/repos.conf
System\-wide repository configuration (Debian unstable and user repos).
.TP
.I /var/lib/mpkg
Installed package database and cached repository lists.
.TP
.I /var/cache/mpkg
Converted \fB.mck\fR package cache and build cache.
.TP
.I /srv/mpkg\-user
Default local user\-upload repository.
.SH SEE ALSO
.I /usr/share/mpkg/examples/hello.mckbuild
__MAN_EOF__
chmod 0644 "$MAN_PATH"

# --- Install PackageKit Spawn Helper ------------------------------------------
info "Installing PackageKit helper -> ${PK_HELPER_PATH}"
cat > "$PK_HELPER_PATH" <<EOF
#!/usr/bin/env bash
exec "${BIN_PATH}" --pk-spawn "\$@"
EOF
chown root:root "$PK_HELPER_PATH"
chmod 0755 "$PK_HELPER_PATH"

if [[ -e /usr/local/bin/mpkg ]]; then
    warn "Found /usr/local/bin/mpkg — it may shadow /usr/bin/mpkg in PATH. Remove it if unused."
fi

# --- Summary ------------------------------------------------------------------
info "System-wide installation complete! (mpkg v1.5.0)"
echo ""
echo "  Binary:          ${BIN_PATH}"
echo "  Private curl:    ${MPKG_CURL}"
[[ -x "$MPKG_WGET" ]] && echo "  Private wget:    ${MPKG_WGET}"
echo "  Config:          ${ETC_DIR}/repos.conf"
echo "  Database:        ${DB_DIR}"
echo "  Cache (.mck):    ${CACHE_DIR}"
(( ENABLE_DEBIAN == 1 ))    && echo "  Debian default:  unstable (sid) [${DEBIAN_ARCHES}]"
(( CREATE_USER_REPO == 1 )) && echo "  User repo:       ${USER_REPO_DIR}"
echo "  Bash completion: ${COMPLETION_PATH}"
echo "  Man page:        ${MAN_PATH}  (try: man mpkg)"
echo "  Example recipe:  ${EXAMPLE_DIR}/hello.mckbuild"
echo "  PackageKit:      ${PK_HELPER_PATH}"
echo ""
echo "Quick test:"
echo "  mpkg --repo-list"
echo "  sudo mpkg -u                        # fetches Debian unstable + user repo indexes"
echo "  sudo mpkg -b htop                   # downloads .deb via private curl, converts to .mck, installs"
echo ""
echo "Offline LFS options:"
echo "  sudo $0 --curl-tar=/path/to/curl.tar.xz --wget-tar=/path/to/wget.tar.gz"
echo ""
echo "To uninstall:"
echo "  sudo $0 --uninstall"
