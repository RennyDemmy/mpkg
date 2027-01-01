cat > /tmp/fix-boot.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

f="./install-mpkg.sh"
[[ -f "$f" ]] || { echo "Missing $f"; exit 1; }

# Ensure numeric 0:0 (safe without /etc/passwd)
sed -i \
  -e 's/-o root -g root/-o 0 -g 0/g' \
  -e 's/chown root:root/chown 0:0/g' \
  -e 's/tar -xf "\$archive" -C "\$work\/extract"/tar --no-same-owner -xf "$archive" -C "$work\/extract"/g' \
  "$f"

# Replace bootstrap_http_get to expose real stderr instead of swallowing it with 2>/dev/null
awk '
    function emit(file,   line) {
        while ((getline line < file) > 0) print line
        close(file)
    }
    skip == 1 {
        if ($0 == "}") skip = 0
        next
    }
    $0 ~ /^bootstrap_http_get\(\) \{/ {
        print "bootstrap_http_get() {"
        print "    local url=\"$1\" dest=\"$2\" depth=\"${3:-0}\""
        print "    (( depth < 8 )) || { warn \"Too many redirects: $url\"; return 1; }"
        print "    local proto rest hostport path host port"
        print "    proto=\"${url%%://*}\"";
        print "    rest=\"${url#*://}\""
        print "    if [[ \"$rest\" == */* ]]; then hostport=\"${rest%%/*}\"; path=\"/${rest#*/}\"; else hostport=\"$rest\"; path=\"/\"; fi"
        print "    if [[ \"$hostport\" == *:* ]]; then host=\"${hostport%%:*}\"; port=\"${hostport#*:}\"; else host=\"$hostport\"; [[ \"$proto\" == \"https\" ]] && port=\"443\" || port=\"80\"; fi"
        print "    local tmp_resp tmp_err"
        print "    tmp_resp=\"$(mktemp /tmp/mpkg.boot.XXXXXX)\""
        print "    tmp_err=\"$(mktemp /tmp/mpkg.err.XXXXXX)\""
        print "    if [[ \"$proto\" == \"http\" ]]; then"
        print "        if ! { exec 3<>\"/dev/tcp/${host}/${port}\"; } 2>\"$tmp_err\"; then"
        print "            warn \"TCP failed for ${host}:${port}: $(tr \"\\n\" \" \" < \"$tmp_err\")\""
        print "            rm -f \"$tmp_resp\" \"$tmp_err\"; return 1"
        print "        fi"
        print "        printf \"GET %s HTTP/1.1\\r\\nHost: %s\\r\\nUser-Agent: mpkg-bootstrap/1.5\\r\\nAccept: */*\\r\\nConnection: close\\r\\n\\r\\n\" \"$path\" \"$host\" >&3"
        print "        cat <&3 > \"$tmp_resp\""
        print "        exec 3<&- 3>&-"
        print "    elif [[ \"$proto\" == \"https\" ]]; then"
        print "        if ! command -v openssl >/dev/null 2>&1; then"
        print "            warn \"openssl not found for HTTPS: $url\""
        print "            rm -f \"$tmp_resp\" \"$tmp_err\"; return 1"
        print "        fi"
        print "        printf \"GET %s HTTP/1.1\\r\\nHost: %s\\r\\nUser-Agent: mpkg-bootstrap/1.5\\r\\nAccept: */*\\r\\nConnection: close\\r\\n\\r\\n\" \"$path\" \"$host\" |"
        print "            openssl s_client -quiet -ign_eof -connect \"${host}:${port}\" -servername \"$host\" > \"$tmp_resp\" 2>\"$tmp_err\" || true"
        print "    else"
        print "        warn \"Unsupported scheme: $proto\""
        print "        rm -f \"$tmp_resp\" \"$tmp_err\"; return 1"
        print "    fi"
        print "    if [[ ! -s \"$tmp_resp\" ]]; then"
        print "        warn \"Empty response from ${host}:${port}: $(head -n 3 \"$tmp_err\" | tr \"\\n\" \" \")\""
        print "        rm -f \"$tmp_resp\" \"$tmp_err\"; return 1"
        print "    fi"
        print "    rm -f \"$tmp_err\""
        print "    local status_line code=\"\" location=\"\" chunked=0 line key val"
        print "    LC_ALL=C exec 3<\"$tmp_resp\""
        print "    if ! LC_ALL=C IFS= read -r -u 3 status_line; then exec 3<&-; rm -f \"$tmp_resp\"; return 1; fi"
        print "    status_line=\"${status_line%$\x27\\r\x27}\""
        print "    read -r _ code _ <<< \"$status_line\""
        print "    while LC_ALL=C IFS= read -r -u 3 line; do"
        print "        line=\"${line%$\x27\\r\x27}\""
        print "        [[ -z \"$line\" ]] && break"
        print "        key=\"${line%%:*}\"; key=\"${key,,}\""
        print "        val=\"${line#*:}\"; val=\"${val#\"${val%%[![:space:]]*}\"}\""
        print "        case \"$key\" in"
        print "            location) location=\"$val\" ;;"
        print "            transfer-encoding) [[ \"${val,,}\" == *chunked* ]] && chunked=1 ;;"
        print "        esac"
        print "    done"
        print "    case \"$code\" in"
        print "        301|302|303|307|308)"
        print "            exec 3<&-; rm -f \"$tmp_resp\""
        print "            [[ -n \"$location\" ]] || { warn \"Redirect ($code) missing Location\"; return 1; }"
        print "            if [[ \"$location\" == /* ]]; then location=\"${proto}://${hostport}${location}\""
        print "            elif [[ \"$location\" != http://* && \"$location\" != https://* ]]; then location=\"${proto}://${hostport}/${location}\"; fi"
        print "            bootstrap_http_get \"$location\" \"$dest\" $((depth + 1)); return $?"
        print "            ;;"
        print "        200)"
        print "            if (( chunked == 1 )); then"
        print "                : > \"$dest\""
        print "                local hex_len chunk_len crlf"
        print "                while LC_ALL=C IFS= read -r -u 3 hex_len; do"
        print "                    hex_len=\"${hex_len%$\x27\\r\x27}\"; hex_len=\"${hex_len%%;*}\""
        print "                    hex_len=\"${hex_len#\"${hex_len%%[![:space:]]*}\"}\"; hex_len=\"${hex_len%\"${hex_len##*[![:space:]]}\"}\""
        print "                    [[ -z \"$hex_len\" ]] && continue"
        print "                    chunk_len=$(( 16#$hex_len )); (( chunk_len == 0 )) && break"
        print "                    LC_ALL=C head -c \"$chunk_len\" <&3 >> \"$dest\" || break"
        print "                    LC_ALL=C IFS= read -r -u 3 crlf || true"
        print "                done"
        print "            else"
        print "                cat <&3 > \"$dest\""
        print "            fi"
        print "            exec 3<&-; rm -f \"$tmp_resp\"; [[ -s \"$dest\" ]]; return $?"
        print "            ;;"
        print "        *)"
        print "            exec 3<&-; rm -f \"$tmp_resp\""
        print "            warn \"HTTP error fetching $url: ${status_line:-unknown}\"; return 1"
        print "            ;;"
        print "    esac"
        print "}"
        skip = 1
        next
    }
    { print }
' "$f" > "${f}.tmp"

mv -f "${f}.tmp" "$f"
chmod +x "$f"
bash -n "$f"
echo "Patched $f"
EOF
chmod +x /tmp/fix-boot.sh
/tmp/fix-boot.sh
rm -f /tmp/fix-boot.sh
./install-mpkg.sh
