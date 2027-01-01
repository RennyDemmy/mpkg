cat > /tmp/fix-sed.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

fix_file() {
    local f="$1"
    [[ -f "$f" ]] || return 0
    awk '
        function replace_lit(s, old, new,   pos) {
            while ((pos = index(s, old)) > 0) {
                s = substr(s, 1, pos - 1) new substr(s, pos + length(old))
            }
            return s
        }
        {
            $0 = replace_lit($0, "s|[/:|[:space:]]|-|g", "s#[/:|[:space:]]#-#g")
            $0 = replace_lit($0, "s|/Packages(\\.(xz|gz|bz2|zst))?$||", "s#/Packages(\\.(xz|gz|bz2|zst))?$##")
            print
        }
    ' "$f" > "${f}.tmp"
    chmod --reference="$f" "${f}.tmp"
    mv -f "${f}.tmp" "$f"
    bash -n "$f"
    echo "Patched & verified: $f"
}

fix_file /usr/bin/mpkg
fix_file ./install-mpkg.sh
EOF
chmod +x /tmp/fix-sed.sh
sudo /tmp/fix-sed.sh
rm -f /tmp/fix-sed.sh
