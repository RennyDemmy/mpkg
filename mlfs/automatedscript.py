#!/usr/bin/env python3
"""
Generate exact, resumable chroot build scripts from live MLFS 13.1 HTML pages
for Chapter 7.7 through Chapter 8.84.

Run on the HOST (requires only Python 3 stdlib + internet access).
Usage:
    python3 generate-mlfs-scripts.py --lfs /mnt/lfs
"""

import argparse
import os
import re
import sys
import time
import urllib.error
import urllib.request
from html.parser import HTMLParser
from pathlib import Path

DEFAULT_BASE_URL = "https://www.linuxfromscratch.org/mlfs/view/stable/"

# Exact ordered list of pages from MLFS 13.1 TOC (excluding prose-only intros)
# Tuple: (relative_url, archive_hint_or_None)
PAGES = [
    # Chapter 7 (remaining sections inside chroot)
    ("chapter07/gettext.html", "gettext-1.0"),
    ("chapter07/bison.html", "bison-3.8.2"),
    ("chapter07/perl.html", "perl-5.44.0"),
    ("chapter07/zlib.html", "zlib-1.3.2"),
    ("chapter07/mpdecimal.html", "mpdecimal-4.0.1"),
    ("chapter07/Python.html", "Python-3.14.7"),
    ("chapter07/texinfo.html", "texinfo-7.3"),
    ("chapter07/util-linux.html", "util-linux-2.42.2"),
    ("chapter07/cleanup.html", None),
    # Chapter 8 (prose-only introduction.html and pkgmgt.html skipped)
    ("chapter08/man-pages.html", "man-pages-6.18"),
    ("chapter08/iana-etc.html", "iana-etc-20260805"),
    ("chapter08/glibc.html", "glibc-2.44"),
    ("chapter08/zlib.html", "zlib-1.3.2"),
    ("chapter08/bzip2.html", "bzip2-1.0.8"),
    ("chapter08/xz.html", "xz-5.8.3"),
    ("chapter08/lz4.html", "lz4-1.10.0"),
    ("chapter08/zstd.html", "zstd-1.5.7"),
    ("chapter08/file.html", "file-5.48"),
    ("chapter08/readline.html", "readline-8.3"),
    ("chapter08/pcre2.html", "pcre2-10.47"),
    ("chapter08/m4.html", "m4-1.4.21"),
    ("chapter08/bc.html", "bc-7.0.3"),
    ("chapter08/flex.html", "flex-2.6.4"),
    ("chapter08/tcl.html", "tcl8.6.18-src"),
    ("chapter08/expect.html", "expect5.45.4"),
    ("chapter08/dejagnu.html", "dejagnu-1.6.3"),
    ("chapter08/ninja.html", "ninja-1.13.2"),
    ("chapter08/pkgconf.html", "pkgconf-3.0.5"),
    ("chapter08/binutils.html", "binutils-2.47"),
    ("chapter08/gmp.html", "gmp-6.3.0"),
    ("chapter08/mpfr.html", "mpfr-4.2.2"),
    ("chapter08/mpc.html", "mpc-1.4.1"),
    ("chapter08/isl.html", "isl-0.28"),
    ("chapter08/attr.html", "attr-2.6.0"),
    ("chapter08/acl.html", "acl-2.4.0"),
    ("chapter08/libcap.html", "libcap-2.78"),
    ("chapter08/libxcrypt.html", "libxcrypt-4.5.2"),
    ("chapter08/shadow.html", "shadow-4.20.2"),
    ("chapter08/gawk.html", "gawk-5.4.1"),
    ("chapter08/gcc.html", "gcc-16.2.0"),
    ("chapter08/ncurses.html", "ncurses-6.6"),
    ("chapter08/sed.html", "sed-4.10"),
    ("chapter08/psmisc.html", "psmisc-23.7"),
    ("chapter08/gettext.html", "gettext-1.0"),
    ("chapter08/bison.html", "bison-3.8.2"),
    ("chapter08/grep.html", "grep-3.12"),
    ("chapter08/bash.html", "bash-5.3"),
    ("chapter08/libtool.html", "libtool-2.6.2"),
    ("chapter08/gdbm.html", "gdbm-1.26"),
    ("chapter08/gperf.html", "gperf-3.3"),
    ("chapter08/expat.html", "expat-2.8.3"),
    ("chapter08/inetutils.html", "inetutils-2.8"),
    ("chapter08/less.html", "less-704"),
    ("chapter08/perl.html", "perl-5.44.0"),
    ("chapter08/autoconf.html", "autoconf-2.73"),
    ("chapter08/automake.html", "automake-1.18.1"),
    ("chapter08/openssl.html", "openssl-4.0.1"),
    ("chapter08/libelf.html", "elfutils-0.195"),
    ("chapter08/libffi.html", "libffi-3.8.0"),
    ("chapter08/sqlite.html", "sqlite-autoconf-3530400"),
    ("chapter08/mpdecimal.html", "mpdecimal-4.0.1"),
    ("chapter08/Python.html", "Python-3.14.7"),
    ("chapter08/flit-core.html", "flit_core-4.0.2"),
    ("chapter08/packaging.html", "packaging-26.3"),
    ("chapter08/wheel.html", "wheel-0.48.0"),
    ("chapter08/setuptools.html", "setuptools-84.0.0"),
    ("chapter08/meson.html", "meson-1.12.0"),
    ("chapter08/kmod.html", "kmod-34.2"),
    ("chapter08/coreutils.html", "coreutils-9.11"),
    ("chapter08/diffutils.html", "diffutils-3.12"),
    ("chapter08/findutils.html", "findutils-4.11.0"),
    ("chapter08/groff.html", "groff-1.24.1"),
    ("chapter08/grub.html", "grub-2.14"),
    ("chapter08/gzip.html", "gzip-1.14"),
    ("chapter08/iproute2.html", "iproute2-7.1.0"),
    ("chapter08/kbd.html", "kbd-2.10.0"),
    ("chapter08/libpipeline.html", "libpipeline-1.5.8"),
    ("chapter08/make.html", "make-4.4.1"),
    ("chapter08/patch.html", "patch-2.8"),
    ("chapter08/tar.html", "tar-1.35"),
    ("chapter08/texinfo.html", "texinfo-7.3"),
    ("chapter08/vim.html", "vim-9.2.1025"),
    ("chapter08/markupsafe.html", "markupsafe-3.0.3"),
    ("chapter08/jinja2.html", "jinja2-3.1.6"),
    ("chapter08/systemd.html", "systemd-261.2"),
    ("chapter08/dbus.html", "dbus-1.16.2"),
    ("chapter08/man-db.html", "man-db-2.13.1"),
    ("chapter08/procps-ng.html", "procps-ng-4.0.7"),
    ("chapter08/util-linux.html", "util-linux-2.42.2"),
    ("chapter08/e2fsprogs.html", "e2fsprogs-1.47.4"),
    ("chapter08/cleanup.html", None),
]


class MLFSPageParser(HTMLParser):
    """Extracts ordered (kind, text) items from LFS/MLFS DocBook XSL HTML."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.items = []
        self.div_stack = []
        self.in_heading = False
        self.heading_buf = []
        self.stop_capture = False
        self.in_pre = False
        self.pre_has_kbd = False
        self.pre_buf = []
        self.in_kbd = False
        self.kbd_buf = []

    def _in_admon(self):
        return any("admon" in classes for classes in self.div_stack)

    def _in_nav(self):
        return any(
            any(c in ("navheader", "navfooter", "toc") for c in classes)
            for classes in self.div_stack
        )

    def handle_starttag(self, tag, attrs):
        attr_map = dict(attrs)
        classes = attr_map.get("class", "").split()

        if tag == "div":
            self.div_stack.append(classes)
        elif tag in ("h1", "h2", "h3", "h4") and not self._in_nav():
            self.in_heading = True
            self.heading_buf = []
        elif tag == "pre" and "userinput" in classes and not self._in_nav():
            self.in_pre = True
            self.pre_has_kbd = False
            self.pre_buf = []
        elif tag == "kbd" and self.in_pre and "command" in classes:
            self.pre_has_kbd = True
            self.in_kbd = True
            self.kbd_buf = []

    def handle_endtag(self, tag):
        if tag == "div" and self.div_stack:
            self.div_stack.pop()
        elif tag in ("h1", "h2", "h3", "h4") and self.in_heading:
            text = re.sub(r"\s+", " ", "".join(self.heading_buf)).strip()
            self.in_heading = False
            if re.search(r"\bContents of\b", text, re.IGNORECASE):
                self.stop_capture = True
            elif text and not self.stop_capture:
                self.items.append(("heading", text))
        elif tag == "kbd" and self.in_kbd:
            cmd = "".join(self.kbd_buf).rstrip()
            self.in_kbd = False
            if cmd and not self.stop_capture:
                kind = "note_cmd" if self._in_admon() else "cmd"
                self.items.append((kind, cmd))
        elif tag == "pre" and self.in_pre:
            if not self.pre_has_kbd and not self.stop_capture:
                cmd = "".join(self.pre_buf).rstrip()
                if cmd:
                    kind = "note_cmd" if self._in_admon() else "cmd"
                    self.items.append((kind, cmd))
            self.in_pre = False
            self.pre_has_kbd = False

    def handle_data(self, data):
        if self.in_heading:
            self.heading_buf.append(data)
        if self.in_kbd:
            self.kbd_buf.append(data)
        elif self.in_pre:
            self.pre_buf.append(data)


TEST_CMD_RE = re.compile(
    r"""(
        ^\s*(?:[\w.]+=[^\s]+\s+)*(?:make|ninja|meson|ctest)\b[^\n]*\b(check|check-root|test|tests|test-suite|test-local)\b
        | ^\s*su\b[^\n]*\b(check|test)\b
        | ^\s*pytest\b
        | ^\s*prove\b
        | ^\s*\./run-tests\b
        | ^\s*expect\s+-c\s+
        | ^\s*LC_ALL=C\s+make\b[^\n]*\b(check|test)\b
    )""",
    re.VERBOSE | re.MULTILINE,
)

HOST_ONLY_RE = re.compile(
    r"(\bumount\b|\bmountpoint\b|\$LFS\b|\btar\s+-cJpf\b|\bchroot\b|^\s*exit\s*$)",
    re.MULTILINE,
)


def comment_block(prefix: str, text: str) -> str:
    return "\n".join(f"# [{prefix}] {line}" if line else f"# [{prefix}]" for line in text.splitlines())


def format_command(cmd: str, rel_path: str, review_notes: list[str]) -> str:
    stripped = cmd.strip()

    # Keep zoneinfo symlink non-interactive using $TIMEZONE (defaults to UTC)
    if "zoneinfo/<xxx>" in stripped:
        review_notes.append(f"{rel_path}: localtime uses ${{TIMEZONE:-UTC}} (override env var when running)")
        return stripped.replace("/usr/share/zoneinfo/<xxx>", '"/usr/share/zoneinfo/${TIMEZONE:-UTC}"')

    # Never let exec /usr/bin/bash replace the runner; next step invokes new bash automatically
    if re.search(r"^\s*exec\s+/usr/bin/bash\b", stripped, re.MULTILINE):
        review_notes.append(f"{rel_path}: commented out 'exec /usr/bin/bash' (runner spawns fresh bash per step)")
        return comment_block("HANDLED-BY-RUNNER", stripped)

    # Interactive commands that would stall automation
    if re.search(r"^\s*(tzselect|passwd\s+root)\b", stripped, re.MULTILINE):
        review_notes.append(f"{rel_path}: commented out interactive command: {stripped.splitlines()[0]}")
        return comment_block("MANUAL", stripped)

    # Remaining placeholder values like <xxx> or <...>
    if "<xxx>" in stripped:
        review_notes.append(f"{rel_path}: commented out placeholder command: {stripped.splitlines()[0]}")
        return comment_block("MANUAL-PLACEHOLDER", stripped)

    # Host-only steps in chapter07/cleanup.html (backup/restore/unmount/exit)
    if rel_path == "chapter07/cleanup.html" and HOST_ONLY_RE.search(stripped):
        review_notes.append(f"{rel_path}: commented out host-only command: {stripped.splitlines()[0]}")
        return comment_block("HOST-ONLY", stripped)

    # Wrap test suites behind RUN_TESTS=0|1
    if TEST_CMD_RE.search(stripped):
        indented = "\n".join("  " + line for line in stripped.splitlines())
        return (
            'if [[ "${RUN_TESTS:-0}" == "1" ]]; then\n'
            f"{indented}\n"
            "fi"
        )

    return stripped


def fetch_html(url: str, retries: int = 3) -> str:
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "mlfs-script-generator/1.0 (https://www.linuxfromscratch.org)"},
    )
    for attempt in range(1, retries + 1):
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except (urllib.error.URLError, TimeoutError) as exc:
            if attempt == retries:
                raise
            print(f"  retry {attempt}/{retries} for {url}: {exc}", file=sys.stderr)
            time.sleep(1.5 * attempt)


def build_step_script(index: int, rel_path: str, archive_hint: str | None, items: list, review_notes: list[str]) -> str:
    title = rel_path.replace("/", " - ").replace(".html", "")
    lines = [
        "#!/usr/bin/bash",
        "set -eEo pipefail",
        "",
        f"# Step {index:03d}: {rel_path}",
        f'STEP_NAME="{index:03d}-{rel_path.replace("/", "-").replace(".html", "")}"',
        'cd /sources',
        'SRC_DIR=""',
        "",
    ]

    if archive_hint:
        lines += [
            f'ARCHIVE="$(find_archive "{archive_hint}")"',
            'echo "==> Extracting $ARCHIVE"',
            '_before="$(mktemp /sources/.ls.XXXXXX)"',
            '_after="$(mktemp /sources/.ls.XXXXXX)"',
            'ls -1A /sources > "$_before"',
            'tar -xf "$ARCHIVE" -C /sources',
            'ls -1A /sources > "$_after"',
            'SRC_DIR="$(comm -13 "$_before" "$_after" | head -n1)"',
            'rm -f "$_before" "$_after"',
            'if [[ -z "$SRC_DIR" ]]; then',
            '  # Fallback if directory already existed from an interrupted run',
            '  SRC_DIR="$(set +o pipefail; tar -tf "$ARCHIVE" | head -n1 | cut -d/ -f1)"',
            'fi',
            'echo "==> Entering /sources/$SRC_DIR"',
            'cd "/sources/$SRC_DIR"',
            "",
        ]

    lines += ["# --- Commands extracted verbatim from MLFS ---", ""]

    for kind, content in items:
        if kind == "heading":
            lines.append(f"# === {content} ===")
            lines.append("")
        elif kind == "note_cmd":
            lines.append(comment_block("NOTE", content))
            lines.append("")
        elif kind == "cmd":
            lines.append(format_command(content, rel_path, review_notes))
            lines.append("")

    if archive_hint:
        lines += [
            "# --- Cleanup source directory ---",
            "cd /sources",
            'if [[ -n "$SRC_DIR" && -d "/sources/$SRC_DIR" ]]; then',
            '  rm -rf "/sources/$SRC_DIR"',
            "fi",
            "",
        ]

    return "\n".join(lines)


RUNNER_SCRIPT = r'''#!/usr/bin/bash
set -eEo pipefail

BASE_DIR="/sources/mlfs-auto"
STEPS_DIR="$BASE_DIR/steps"
DONE_DIR="$BASE_DIR/done"
LOG_DIR="$BASE_DIR/logs"

export RUN_TESTS="${RUN_TESTS:-0}"
export TIMEZONE="${TIMEZONE:-UTC}"
export MAKEFLAGS="${MAKEFLAGS:--j$(nproc)}"

START_FROM=""
ONLY_STEP=""
STOP_AFTER=""
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from) START_FROM="$2"; shift 2 ;;
    --only) ONLY_STEP="$2"; shift 2 ;;
    --stop-after) STOP_AFTER="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --tests) RUN_TESTS=1; shift ;;
    --tz) TIMEZONE="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$DONE_DIR" "$LOG_DIR"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "ERROR: Run this script as root inside chroot." >&2
  exit 1
fi

if [[ ! -d /sources ]]; then
  echo "ERROR: /sources directory not found. Are you inside chroot?" >&2
  exit 1
fi

find_archive() {
  local hint="$1"
  local norm_hint="${hint,,}"
  norm_hint="${norm_hint//_/-}"

  local f base norm_base
  shopt -s nullglob
  for f in /sources/*.tar.xz /sources/*.tar.gz /sources/*.tar.bz2 /sources/*.tar.zst /sources/*.tgz; do
    base="$(basename "$f")"
    case "$base" in
      *.patch*) continue ;;
    esac
    norm_base="${base,,}"
    norm_base="${norm_base//_/-}"
    # Strip archive extension
    norm_base="${norm_base%.tar.xz}"
    norm_base="${norm_base%.tar.gz}"
    norm_base="${norm_base%.tar.bz2}"
    norm_base="${norm_base%.tar.zst}"
    norm_base="${norm_base%.tgz}"
    if [[ "$norm_base" == "$norm_hint" ]]; then
      echo "$f"
      return 0
    fi
  done

  echo "ERROR: Could not find archive matching '$hint' in /sources" >&2
  return 1
}
export -f find_archive

echo "MLFS Chroot Runner"
echo "  RUN_TESTS = $RUN_TESTS"
echo "  TIMEZONE  = $TIMEZONE"
echo "  MAKEFLAGS = $MAKEFLAGS"
echo "  LOGS      = $LOG_DIR"
echo ""

STARTED=0
[[ -z "$START_FROM" ]] && STARTED=1

for step in "$STEPS_DIR"/*.sh; do
  name="$(basename "$step" .sh)"

  if [[ -n "$ONLY_STEP" ]]; then
    [[ "$name" != *"$ONLY_STEP"* ]] && continue
  else
    if [[ "$STARTED" -eq 0 ]]; then
      [[ "$name" == *"$START_FROM"* ]] && STARTED=1 || continue
    fi
    if [[ -f "$DONE_DIR/$name" ]]; then
      echo "[SKIP] $name (already completed)"
      if [[ -n "$STOP_AFTER" && "$name" == *"$STOP_AFTER"* ]]; then
        break
      fi
      continue
    fi
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] $name"
    continue
  fi

  log="$LOG_DIR/$name.log"
  echo "[START] $name ($(date '+%F %T'))"
  # Run each step in a fresh /usr/bin/bash so newly installed bash/glibc take effect
  if /usr/bin/bash "$step" 2>&1 | tee "$log"; then
    touch "$DONE_DIR/$name"
    echo "[DONE]  $name ($(date '+%F %T'))"
  else
    echo "[FAIL]  $name — inspect $log" >&2
    exit 1
  fi

  if [[ -n "$STOP_AFTER" && "$name" == *"$STOP_AFTER"* ]]; then
    echo "Reached --stop-after=$STOP_AFTER, stopping cleanly."
    break
  fi
done

echo ""
echo "All requested steps completed."
echo "Remember to run manually after Chapter 8 finishes:"
echo "  passwd root   (to set the root password)"
echo "  Continue with Chapter 9 (System Configuration) & Chapter 10 (Kernel/GRUB)."
'''


def main():
    parser = argparse.ArgumentParser(description="Generate MLFS 13.1 chroot automation scripts.")
    parser.add_argument("--lfs", default=os.environ.get("LFS", "/mnt/lfs"), help="Path to $LFS mount")
    parser.add_argument("--out", default=None, help="Output dir (default: <LFS>/sources/mlfs-auto)")
    parser.add_argument("--base-url", default=DEFAULT_BASE_URL, help="MLFS book base URL")
    parser.add_argument("--delay", type=float, default=0.15, help="Delay between requests (seconds)")
    args = parser.parse_args()

    out_dir = Path(args.out) if args.out else Path(args.lfs) / "sources" / "mlfs-auto"
    steps_dir = out_dir / "steps"
    steps_dir.mkdir(parents=True, exist_ok=True)
    base_url = args.base_url.rstrip("/") + "/"

    review_notes: list[str] = []

    for idx, (rel_path, archive_hint) in enumerate(PAGES, start=1):
        url = base_url + rel_path
        print(f"[{idx:03d}/{len(PAGES)}] Fetching {url}")
        html_doc = fetch_html(url)

        hp = MLFSPageParser()
        hp.feed(html_doc)

        script_text = build_step_script(idx, rel_path, archive_hint, hp.items, review_notes)
        slug = rel_path.replace("/", "-").replace(".html", "")
        step_file = steps_dir / f"{idx:03d}-{slug}.sh"
        step_file.write_text(script_text, encoding="utf-8")
        step_file.chmod(0o755)

        if args.delay > 0:
            time.sleep(args.delay)

    runner_path = out_dir / "run-mlfs-chroot.sh"
    runner_path.write_text(RUNNER_SCRIPT, encoding="utf-8")
    runner_path.chmod(0o755)

    notes_path = out_dir / "REVIEW-NOTES.txt"
    notes_path.write_text("\n".join(review_notes) + "\n", encoding="utf-8")

    print(f"\nGenerated {len(PAGES)} step scripts in {steps_dir}")
    print(f"Runner written to: {runner_path}")
    print(f"Review notes written to: {notes_path}")
    if review_notes:
        print("\nItems flagged for quick review:")
        for note in review_notes:
            print(f"  - {note}")


if __name__ == "__main__":
    main()
