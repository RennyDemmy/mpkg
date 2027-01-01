cat > /tmp/fix-boot.sh <<'__PATCH_SCRIPT__'
#!/usr/bin/env bash
set -euo pipefail

f="./install-mpkg.sh"
[[ -f "$f" ]] || { printf 'ERROR: Missing %s\n' "$f" >&2; exit 1; }

mapfile -t orig < "$f"
out=()
skip=0
replaced_fn=0

old_tar='tar -xf "$archive" -C "$work/extract"'
new_tar='tar --no-same-owner -xf "$archive" -C "$work/extract"'
old_s1='s|[/:|[:space:]]|-|g'
new_s1='s#[/:|[:space:]]#-#g'
old_s2='s|/Packages(\.(xz|gz|bz2|zst))?$||'
new_s2='s#/Packages(\.(xz|gz|bz2|zst))?$##'

for line in "${orig[@]}"; do
    if (( skip == 1 )); then
        [[ "$line" == "}" ]] && skip=0
        continue
    fi

    if [[ "$line" == "bootstrap_http_get() {" ]]; then
        while IFS= read -r rep_line; do
            out+=("$rep_line")
        done <<'__NEW_BOOT_FN__'
bootstrap_http_get() {
    local url="$1" dest="$2" depth="${3:-0}"
    (( depth < 8 )) || { warn "Too many redirects while fetching: $url"; return 1; }

    if [[ ! -s /etc/resolv.conf ]]; then
        warn "/etc/resolv.conf is missing or empty — DNS will fail inside this chroot."
    fi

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

    local tmp_resp="/tmp/mpkg.boot.$$.${depth}"
    local tmp_err="/tmp/mpkg.err.$$.${depth}"
    : > "$tmp_resp"
    : > "$tmp_err"

    local req
    printf -v req 'GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: mpkg-bootstrap/1.5\r\nAccept: */*\r\nConnection: close\r\n\r\n' "$path" "$host"

    if [[ "$proto" == "http" ]]; then
        if ! { exec 3<>"/dev/tcp/${host}/${port}"; } 2>"$tmp_err"; then
            local etxt=""
            [[ -f "$tmp_err" ]] && etxt="$(<"$tmp_err")"
            etxt="${etxt//$'\n'/ }"
            warn "TCP failed for ${host}:${port}: ${etxt:-unknown error}"
            return 1
        fi
        printf '%s' "$req" >&3
        cat <&3 > "$tmp_resp"
        exec 3<&- 3>&-
    elif [[ "$proto" == "https" ]]; then
        if ! type -P openssl >/dev/null 2>&1; then
            warn "openssl not found for HTTPS: $url"
            return 1
        fi
        printf '%s' "$req" | openssl s_client -quiet -ign_eof -connect "${host}:${port}" -servername "$host" > "$tmp_resp" 2>"$tmp_err" || true
    else
        warn "Unsupported URL scheme: $proto"
        return 1
    fi

    if [[ ! -s "$tmp_resp" ]]; then
        local etxt=""
        [[ -f "$tmp_err" ]] && etxt="$(<"$tmp_err")"
        etxt="${etxt//$'\n'/ }"
        warn "Empty response from ${host}:${port}: ${etxt:-no stderr output}"
        return 1
    fi

    local status_line code="" location="" chunked=0 hline key val _
    LC_ALL=C exec 3<"$tmp_resp"
    if ! LC_ALL=C IFS= read -r -u 3 status_line; then
        exec 3<&-
        return 1
    fi
    status_line="${status_line%$'\r'}"
    read -r _ code _ <<< "$status_line"

    while LC_ALL=C IFS= read -r -u 3 hline; do
        hline="${hline%$'\r'}"
        [[ -z "$hline" ]] && break
        key="${hline%%:*}"
        key="${key,,}"
        val="${hline#*:}"
        val="${val#"${val%%[![:space:]]*}"}"
        case "$key" in
            location)          location="$val" ;;
            transfer-encoding) [[ "${val,,}" == *chunked* ]] && chunked=1 ;;
        esac
    done

    case "$code" in
        301|302|303|307|308)
            exec 3<&-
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
            [[ -s "$dest" ]]
            return $?
            ;;
        *)
            exec 3<&-
            warn "HTTP error fetching $url: ${status_line:-unknown}"
            return 1
            ;;
    esac
}
__NEW_BOOT_FN__
        replaced_fn=1
        skip=1
        continue
    fi

    line="${line//-o root -g root/-o 0 -g 0}"
    line="${line//chown root:root/chown 0:0}"
    line="${line//"$old_tar"/"$new_tar"}"
    line="${line//"$old_s1"/"$new_s1"}"
    line="${line//"$old_s2"/"$new_s2"}"
    out+=("$line")
done

printf '%s\n' "${out[@]}" > "$f"
bash -n "$f"
printf 'Patched %s (bootstrap_http_get replaced: %d)\n' "$f" "$replaced_fn"
__PATCH_SCRIPT__

bash /tmp/fix-boot.sh
./install-mpkg.sh
