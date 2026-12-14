#!/usr/bin/env bash
# update-agents — Update all hydra-heads provider CLI binaries
# Source: https://github.com/cjangrist/hydra-heads/tree/main/hydra_heads/providers
#
# Provider → Binary mapping (from repo):
#   claude.py   → claude   (Claude Code)
#   codex.py    → codex    (Codex CLI)
#   gemini.py   → agy      (Antigravity CLI — Gemini 3.1 Pro; legacy gemini CLI retired 2026-06-18)
#   goose.py    → goose    (Goose)
#   grok.py     → grok     (Grok Build)
#   kilo.py     → kilo     (Kilo Code)
#   kimi.py     → kimi     (Kimi Code)
#   opencode.py → opencode (OpenCode)
#   pi.py       → pi       (Pi Coding Agent)
#   qwen.py     → qwen     (Qwen Code)
#
# Compatible with bash 3.2+ (macOS default).

set -eo pipefail

# ── Config ────────────────────────────────────────────────────────────────────
# PROVIDER_DEFS describes how to UPDATE a binary that is already installed.
# Each line: "binary|method|package"
#   npm|@scope/pkg    → npm install -g @scope/pkg@latest
#   go|module@latest  → go install module@latest
#   pip|pkg           → pip install --upgrade pkg
#   cargo|pkg         → cargo install pkg --force
#   custom|command    → eval command
#
# Most providers ship their own self-update subcommand, so their method is
# "custom" and the package is that subcommand. A self-update subcommand cannot
# bootstrap a binary that does not exist yet, so first-install is a separate
# concern, handled by install_command_for() below.
#
# Edit these if your install sources differ.

# goose's built-in self-updater is broken: since 1.60.0, `goose update` panics
# while verifying the release attestation (aaif-goose/goose#13643 — goose-cli
# builds sigstore-verify with default-features = false, so sigstore-crypto 0.16
# ships no CryptoProvider and default_provider() panics). The panic happens in
# the running binary, so a 1.60.x goose can never update itself and must be
# reinstalled by hand. Both the update and first-install paths therefore run the
# vendor installer, which downloads the same stable artifact and replaces
# ~/.local/bin/goose in place.
GOOSE_INSTALL_CMD='curl -fsSL https://github.com/aaif-goose/goose/releases/download/stable/download_cli.sh | CONFIGURE=false bash'
CODEX_UPDATE_CMD='codex update'
CLAUDE_UPDATE_CMD='claude update'
if [ "$(uname -s)" = Darwin ]; then
    GOOSE_INSTALL_CMD=install_goose_from_release
    CODEX_UPDATE_CMD=install_codex_npm
    CLAUDE_UPDATE_CMD=install_claude_from_release
fi

PROVIDER_DEFS="\
agy|custom|agy update
claude|custom|${CLAUDE_UPDATE_CMD}
codex|custom|${CODEX_UPDATE_CMD}
goose|custom|${GOOSE_INSTALL_CMD}
grok|custom|grok update
kilo|custom|kilo upgrade
kimi|custom|kimi update
opencode|custom|opencode upgrade
pi|custom|pi update --all
qwen|npm|@qwen-code/qwen-code"

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
DIM='\033[2m'
BOLD='\033[1m'
RESET='\033[0m'

# ── State ─────────────────────────────────────────────────────────────────────
UPDATED=""
FAILED=""
SKIPPED=""
DRY_RUN=false
PARALLEL=false
RC_SNAPSHOT_DIR=""

# ── Usage ─────────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] [provider ...]

Update all (or specified) hydra-heads provider CLI binaries.

Options:
  -n, --dry-run     Show what would be done without executing
  -p, --parallel    Run updates in parallel (faster, noisier output)
  -l, --list        List all configured providers and exit
  -c, --check       Check which providers are installed and their versions
  -h, --help        Show this help

Examples:
  $(basename "$0")                  # Update all providers
  $(basename "$0") claude codex     # Update only claude and codex
  $(basename "$0") -n               # Dry run — show commands only
  $(basename "$0") -c               # Check installed versions
EOF
    exit 0
}

# ── Helpers ───────────────────────────────────────────────────────────────────
log_info()  { printf "${CYAN}[INFO]${RESET}  %b\n" "$*"; }
log_ok()    { printf "${GREEN}[  OK]${RESET}  %b\n" "$*"; }
log_warn()  { printf "${YELLOW}[WARN]${RESET}  %b\n" "$*"; }
log_fail()  { printf "${RED}[FAIL]${RESET}  %b\n" "$*"; }
log_dim()   { printf "${DIM}       %b${RESET}\n" "$*"; }

get_version() {
    local bin="$1"
    local ver=""
    # Merge stderr (some tools like pi write version to stderr); filter node deprecation noise.
    # Only try --version / -v flags — never bare subcommand 'version' which can invoke an agent.
    for flag in --version -v; do
        ver=$("$bin" $flag 2>&1 | grep -v -E '^\(node:[0-9]+\)|^\(Use |DeprecationWarning' | head -1) && [ -n "$ver" ] && {
            echo "$ver"
            return 0
        }
    done
    # Fallback: check pip package metadata
    ver=$(pip show "$bin" 2>/dev/null | grep -i '^Version:' | awk '{print $2}')
    [ -n "$ver" ] && { echo "$ver"; return 0; }
    echo "unknown"
}

get_bin_path() {
    command -v "$1" 2>/dev/null || echo ""
}

# Lookup a provider definition by binary name. Prints "binary|method|package" or nothing.
lookup_provider() {
    local name="$1"
    echo "$PROVIDER_DEFS" | grep "^${name}|" | head -1
}

# Get sorted list of all provider binary names
all_provider_names() {
    echo "$PROVIDER_DEFS" | cut -d'|' -f1 | sort
}

# Official non-interactive first-install command for a "custom" provider, or empty
# if none is known. Only consulted when the binary is absent — an installed binary
# always updates through its own PROVIDER_DEFS entry.
#
# These are the vendors' documented one-liners. They live in a case statement rather
# than a fourth PROVIDER_DEFS field because most contain a pipe, which would collide
# with that table's '|' separator.
#
# Two host-verified quirks are baked in:
#   pi       — pi.dev's installer shows an interactive reinstall menu whenever a
#              controlling tty is present (it reads /dev/tty directly, so redirecting
#              stdin is not enough). setsid detaches the controlling terminal and
#              forces the installer's no-tty branch, which never prompts.
#   opencode — its installer hardcodes INSTALL_DIR=$HOME/.opencode/bin (it no longer
#              honours XDG_BIN_DIR) and then appends a PATH line to the user's shell
#              rc file, which does nothing for the current process. --no-modify-path
#              suppresses that edit and the symlink puts opencode on the same PATH
#              entry every other provider installs to.
install_command_for() {
    case "$1" in
        agy)      echo 'curl -fsSL https://antigravity.google/cli/install.sh | bash' ;;
        claude)   if [ "$(uname -s)" = Darwin ]; then echo install_claude_from_release; else echo 'curl -fsSL https://claude.ai/install.sh | bash'; fi ;;
        codex)    if [ "$(uname -s)" = Darwin ]; then echo install_codex_npm; else echo 'curl -fsSL https://chatgpt.com/codex/install.sh | sh'; fi ;;
        goose)    echo "$GOOSE_INSTALL_CMD" ;;
        grok)     echo 'curl -fsSL https://x.ai/cli/install.sh | bash' ;;
        kilo)     echo 'npm install -g @kilocode/cli' ;;
        kimi)     echo 'npm install -g @moonshot-ai/kimi-code' ;;
        opencode) echo 'curl -fsSL https://opencode.ai/install | bash -s -- --no-modify-path && mkdir -p "$HOME/.local/bin" && ln -sf "$HOME/.opencode/bin/opencode" "$HOME/.local/bin/opencode"' ;;
        pi)
            # macOS has no setsid command, but Python provides the same syscall.
            # Keep the vendor installer's no-controlling-TTY behavior on both OSes.
            if command -v setsid >/dev/null 2>&1; then
                echo 'curl -fsSL https://pi.dev/install.sh | setsid sh'
            else
                echo 'curl -fsSL https://pi.dev/install.sh | python -c '\''import os; os.setsid(); os.execvp("sh", ["sh"])'\'''
            fi
            ;;
        *)        echo "" ;;
    esac
}

install_codex_npm() {
    local previous="$HOME/.local/bin/codex" archive_dir
    npm install -g --no-audit --no-fund @openai/codex@latest || return
    local npm_codex
    npm_codex="$(npm prefix -g)/bin/codex"
    if [ ! -e "$npm_codex" ] && [ ! -L "$npm_codex" ]; then
        log_fail "npm completed without installing codex"
        return 1
    fi
    if [ "$previous" != "$npm_codex" ] && { [ -e "$previous" ] || [ -L "$previous" ]; }; then
        archive_dir="$HOME/trash/$(date -u +%Y%m%dT%H%M%SZ)_previous_codex_binary"
        mkdir -p "$archive_dir"
        mv "$previous" "$archive_dir/"
    fi
}

install_claude_from_release() {
    local base version platform manifest compressed_manifest checksum compressed_checksum size
    local download_dir archive binary staging archive_dir transfer_status current_version
    base=https://downloads.claude.ai/claude-code-releases
    case "$(uname -m)" in
        arm64) platform=darwin-arm64 ;;
        x86_64) platform=darwin-x64 ;;
        *) log_fail "unsupported macOS Claude architecture: $(uname -m)"; return 1 ;;
    esac
    version=$(curl --fail --silent --show-error --location --retry 5 --retry-all-errors \
        --connect-timeout 20 --max-time 120 "$base/latest") || return
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { log_fail "invalid Claude release version"; return 1; }
    current_version=$(claude --version 2>/dev/null | awk '{print $1}' || true)
    [ "$current_version" != "$version" ] || return 0
    manifest=$(curl --fail --silent --show-error --location --retry 5 --retry-all-errors \
        --connect-timeout 20 --max-time 120 "$base/$version/manifest.json") || return
    compressed_manifest=$(curl --fail --silent --show-error --location --retry 5 --retry-all-errors \
        --connect-timeout 20 --max-time 120 "$base/$version/manifest.zst.json") || return
    checksum=$(printf '%s' "$manifest" | jq -er --arg platform "$platform" '.platforms[$platform].checksum') || return
    compressed_checksum=$(printf '%s' "$compressed_manifest" | jq -er --arg platform "$platform" '.platforms[$platform].checksum') || return
    size=$(printf '%s' "$manifest" | jq -er --arg platform "$platform" '.platforms[$platform].size') || return
    [[ "$checksum" =~ ^[a-f0-9]{64}$ && "$compressed_checksum" =~ ^[a-f0-9]{64}$ && "$size" =~ ^[1-9][0-9]*$ ]] || {
        log_fail "invalid Claude release manifest"; return 1;
    }
    command -v zstd >/dev/null 2>&1 || { log_fail "zstd is required for Claude on macOS"; return 1; }
    download_dir="$HOME/.claude/downloads"
    mkdir -p "$download_dir" "$HOME/trash"
    archive="$download_dir/claude-$version-$platform.zst"
    binary="$download_dir/claude-$version-$platform"
    if [ ! -f "$archive" ] || [ "$(shasum -a 256 "$archive" | cut -d' ' -f1)" != "$compressed_checksum" ]; then
        transfer_status=0
        curl --fail --silent --show-error --location --retry 8 --retry-all-errors \
            --connect-timeout 20 --speed-limit 1024 --speed-time 120 --max-time 1200 \
            --continue-at - --output "$archive" "$base/$version/$platform/claude.zst" || transfer_status=$?
        if [ "$transfer_status" -eq 33 ]; then
            archive_dir="$HOME/trash/$(date -u +%Y%m%dT%H%M%SZ)_invalid_claude_download"
            mkdir -p "$archive_dir"
            mv "$archive" "$archive_dir/"
            log_fail "Claude server refused the resumed download; retry from the beginning next run"
            return 1
        fi
        if [ "$transfer_status" -ne 0 ]; then log_fail "Claude download stopped (curl $transfer_status); resume on the next run"; return 1; fi
    fi
    if [ "$(shasum -a 256 "$archive" | cut -d' ' -f1)" != "$compressed_checksum" ]; then
        log_fail "Claude compressed archive checksum mismatch"
        return 1
    fi
    staging="$binary.assembling.$$"
    zstd -d -q -c "$archive" > "$staging" || return
    perl -e 'truncate($ARGV[0], $ARGV[1]) or die $!' "$staging" "$size" || return
    if [ "$(shasum -a 256 "$staging" | cut -d' ' -f1)" != "$checksum" ]; then
        log_fail "Claude executable checksum mismatch"
        return 1
    fi
    chmod 755 "$staging"
    mv "$staging" "$binary"
    (cd "$download_dir" && "$binary" install "$version") || return
    current_version=$(claude --version 2>/dev/null | awk '{print $1}' || true)
    [ "$current_version" = "$version" ] || { log_fail "Claude installer did not activate version $version"; return 1; }
}

install_goose_from_release() {
    local asset metadata digest url cache_dir archive installed_digest staging archive_dir transfer_status
    case "$(uname -m)" in
        arm64) asset=goose-aarch64-apple-darwin.tar.bz2 ;;
        x86_64) asset=goose-x86_64-apple-darwin.tar.bz2 ;;
        *) log_fail "unsupported macOS Goose architecture: $(uname -m)"; return 1 ;;
    esac
    metadata=$(curl --fail --silent --show-error --location --retry 5 --retry-all-errors \
        https://api.github.com/repos/aaif-goose/goose/releases/tags/stable) || return
    digest=$(printf '%s' "$metadata" | jq -er --arg asset "$asset" '.assets[] | select(.name == $asset) | .digest') || return
    url=$(printf '%s' "$metadata" | jq -er --arg asset "$asset" '.assets[] | select(.name == $asset) | .browser_download_url') || return
    [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || { log_fail "missing Goose release digest"; return 1; }
    cache_dir="$HOME/.cache/hydra-heads/downloads"
    mkdir -p "$cache_dir" "$HOME/.local/bin" "$HOME/trash"
    archive="$cache_dir/${digest#sha256:}-$asset"
    installed_digest=$(cat "$cache_dir/installed-goose.sha256" 2>/dev/null || true)
    if [ -x "$HOME/.local/bin/goose" ] && [ "$installed_digest" = "${digest#sha256:}" ]; then return 0; fi
    if [ -f "$HOME/$asset" ] && [ ! -e "$archive" ]; then mv "$HOME/$asset" "$archive"; fi
    if [ ! -f "$archive" ] || [ "$(shasum -a 256 "$archive" | cut -d' ' -f1)" != "${digest#sha256:}" ]; then
        transfer_status=0
        curl --fail --silent --show-error --location --retry 8 --retry-all-errors --continue-at - \
            --output "$archive" "$url" || transfer_status=$?
        if [ "$transfer_status" -eq 33 ]; then
            archive_dir="$HOME/trash/$(date -u +%Y%m%dT%H%M%SZ)_invalid_goose_download"
            mkdir -p "$archive_dir"
            mv "$archive" "$archive_dir/"
            transfer_status=0
            curl --fail --silent --show-error --location --retry 8 --retry-all-errors \
                --output "$archive" "$url" || transfer_status=$?
        fi
        if [ "$transfer_status" -ne 0 ]; then log_fail "Goose download stopped (curl $transfer_status); resume on the next run"; return 1; fi
    fi
    if [ "$(shasum -a 256 "$archive" | cut -d' ' -f1)" != "${digest#sha256:}" ]; then
        archive_dir="$HOME/trash/$(date -u +%Y%m%dT%H%M%SZ)_invalid_goose_download"
        mkdir -p "$archive_dir"
        mv "$archive" "$archive_dir/"
        log_fail "Goose checksum mismatch"
        return 1
    fi
    tar -xjf "$archive" -C "$cache_dir" ./goose || return
    staging="$HOME/.local/bin/.goose.new.$$"
    install -m 0755 "$cache_dir/goose" "$staging" || return
    if [ -e "$HOME/.local/bin/goose" ]; then
        archive_dir="$HOME/trash/$(date -u +%Y%m%dT%H%M%SZ)_previous_goose_binary"
        mkdir -p "$archive_dir"
        mv "$HOME/.local/bin/goose" "$archive_dir/" || return
    fi
    mv "$staging" "$HOME/.local/bin/goose" || return
    printf '%s\n' "${digest#sha256:}" > "$cache_dir/installed-goose.sha256"
}

# ── Shell startup file protection ────────────────────────────────────────────
# Several vendor installers append their own PATH block to the operator's shell
# startup files, and most offer no way to decline:
#
#   agy   — the served install.sh accepts only --dir and --help. The --skip-path
#           and --skip-aliases flags in Google's docs are NOT implemented in it,
#           and passing one aborts the install with "Unknown parameter". The
#           binary's own `agy install` step writes the rc entry.
#   grok  — rewrites the rc file unconditionally, and also drops a
#           <rcfile>.bak.<epoch> copy beside it.
#
# On a machine whose dotfiles are managed (chezmoi here, but stow or a plain git
# repo have the same problem) those edits are written outside the source of
# truth, so they are silently reverted by the next apply — and until then they
# are duplicates, because every provider lands in a directory that is already on
# PATH. grok's zsh block additionally runs a second `compinit`.
#
# So every provider action is bracketed: copy these files first, compare after,
# and put back whatever the installer touched. This is deliberately generic
# rather than a per-installer flag, because it also covers whichever vendor
# adds the behaviour next.
#
# Reverting is safe for the current provider set precisely because none of them
# depends on the line being removed: agy installs into ~/.local/bin directly,
# grok and opencode are symlinked into it, and the post-install PATH check below
# fails loudly if a provider ever stops being reachable without its rc edit.
SHELL_RC_FILES="${HOME}/.zshrc ${HOME}/.zshenv ${HOME}/.zprofile ${HOME}/.bashrc ${HOME}/.bash_profile ${HOME}/.profile"

# Copy the shell startup files aside, before an installer gets a chance to edit
# them. Files that do not exist are skipped, so a file an installer creates from
# nothing is reported rather than deleted.
snapshot_shell_rc_files() {
    [ -n "$RC_SNAPSHOT_DIR" ] || return 0
    mkdir -p "$RC_SNAPSHOT_DIR" 2>/dev/null || return 0
    for rc_file in $SHELL_RC_FILES; do
        if [ -f "$rc_file" ]; then
            cp -p "$rc_file" "${RC_SNAPSHOT_DIR}/$(basename "$rc_file")" 2>/dev/null || true
        fi
    done
    return 0
}

# Put back any shell startup file the just-run command modified, keeping a copy
# of the installer's version for inspection. Prints the names of the files it
# reverted, or nothing when the installer left them alone.
restore_shell_rc_files() {
    local provider_name="$1"
    local reverted=""
    [ -n "$RC_SNAPSHOT_DIR" ] || { echo ""; return 0; }
    for rc_file in $SHELL_RC_FILES; do
        local base saved
        base=$(basename "$rc_file")
        saved="${RC_SNAPSHOT_DIR}/${base}"
        [ -f "$saved" ] || continue
        [ -f "$rc_file" ] || continue
        if ! cmp -s "$saved" "$rc_file"; then
            cp -p "$rc_file" "${RC_SNAPSHOT_DIR}/${base}.${provider_name}-edit" 2>/dev/null || true
            cp -p "$saved" "$rc_file" 2>/dev/null && reverted="${reverted} ${base}"
        fi
    done
    echo "$reverted"
    return 0
}

# ── Core update logic ────────────────────────────────────────────────────────
update_provider() {
    local name="$1"
    local def
    def=$(lookup_provider "$name")

    if [ -z "$def" ]; then
        log_fail "unknown provider: $name"
        return 1
    fi

    local method package
    method=$(echo "$def" | cut -d'|' -f2)
    package=$(echo "$def" | cut -d'|' -f3-)

    local bin_path
    bin_path=$(get_bin_path "$name")

    local old_ver="not installed"
    if [ -n "$bin_path" ]; then
        old_ver=$(get_version "$name")
    fi

    # A missing binary cannot run its own self-update subcommand — that is what makes
    # `agy update` exit 127 on a host with no agy. Swap in the vendor's first-install
    # one-liner for that case. Methods that install from a package spec (npm/go/pip/
    # cargo) already bootstrap a missing binary correctly, so they are left alone.
    local action="update"
    if [ -z "$bin_path" ] && [ "$method" = "custom" ]; then
        local install_cmd
        install_cmd=$(install_command_for "$name")
        if [ -z "$install_cmd" ]; then
            echo ""
            log_info "${BOLD}${name}${RESET} ${DIM}(${method}: ${package})${RESET}"
            log_fail "$name is not installed and has no install command configured"
            log_dim "add one to install_command_for() in this script"
            FAILED="${FAILED} ${name}"
            return 1
        fi
        action="install"
        method="install"
        package="$install_cmd"
    fi

    echo ""
    log_info "${BOLD}${name}${RESET} ${DIM}(${method}: ${package})${RESET}"
    if [ -n "$bin_path" ]; then
        log_dim "path: $bin_path"
        log_dim "current: $old_ver"
    else
        log_warn "binary '$name' not found in PATH — installing"
    fi

    if $DRY_RUN; then
        case "$method" in
            npm)     log_dim "[dry-run] npm install -g ${package}@latest" ;;
            go)      log_dim "[dry-run] go install ${package}" ;;
            pip)     log_dim "[dry-run] pip install --upgrade --break-system-packages ${package}" ;;
            cargo)   log_dim "[dry-run] cargo install ${package} --force" ;;
            custom)  log_dim "[dry-run] ${package}" ;;
            install) log_dim "[dry-run] ${package}" ;;
            *)       log_fail "unknown method: $method" ;;
        esac
        SKIPPED="${SKIPPED} ${name}"
        return 0
    fi

    # stdin is closed on every path so an installer that probes it cannot stall a
    # non-interactive run. Installers that read /dev/tty directly instead of stdin
    # need their own guard — see the pi entry in install_command_for().
    snapshot_shell_rc_files

    local output=""
    local rc=0
    case "$method" in
        npm)     output=$(npm install -g "${package}@latest" 2>&1 </dev/null) || rc=$? ;;
        go)      output=$(go install "$package" 2>&1 </dev/null) || rc=$? ;;
        pip)     output=$(pip install --upgrade --break-system-packages "$package" 2>&1 </dev/null) || rc=$? ;;
        cargo)   output=$(cargo install "$package" --force 2>&1 </dev/null) || rc=$? ;;
        custom)  output=$(eval "$package" 2>&1 </dev/null) || rc=$? ;;
        install) output=$(eval "$package" 2>&1 </dev/null) || rc=$? ;;
        *)
            log_fail "unknown install method '$method' for $name"
            FAILED="${FAILED} ${name}"
            return 1
            ;;
    esac

    # Runs whether the command succeeded or failed — an installer that errors out
    # part-way can still have edited the rc files before dying.
    local reverted_rc_files
    reverted_rc_files=$(restore_shell_rc_files "$name")
    if [ -n "$reverted_rc_files" ]; then
        log_warn "$name's installer edited shell startup files — reverted:${reverted_rc_files}"
        log_dim "installer's version kept for inspection in ${RC_SNAPSHOT_DIR}"
    fi

    if [ "$rc" -ne 0 ]; then
        log_fail "$name $action failed (exit $rc)"
        echo "$output" | while IFS= read -r line; do log_dim "$line"; done
        FAILED="${FAILED} ${name}"
        return 1
    fi

    # A fresh install lands in a directory whose contents bash may have already
    # resolved, so drop the command hash table before looking the binary up again.
    hash -r 2>/dev/null || true
    bin_path=$(get_bin_path "$name")
    if [ -z "$bin_path" ]; then
        log_fail "$name $action reported success but '$name' is still not on PATH"
        log_dim "installer output follows:"
        echo "$output" | while IFS= read -r line; do log_dim "$line"; done
        FAILED="${FAILED} ${name}"
        return 1
    fi

    local new_ver
    new_ver=$(get_version "$name")
    if [ "$old_ver" != "$new_ver" ]; then
        log_ok "$name: ${old_ver} → ${GREEN}${new_ver}${RESET}"
    else
        log_ok "$name: ${new_ver} ${DIM}(unchanged)${RESET}"
    fi
    UPDATED="${UPDATED} ${name}"
}

# ── List / Check modes ───────────────────────────────────────────────────────
list_providers() {
    printf "\n${BOLD}Configured providers:${RESET}\n\n"
    printf "  ${DIM}%-12s %-8s %s${RESET}\n" "BINARY" "METHOD" "PACKAGE"
    echo "  ────────── ──────── ─────────────────────────────────"
    echo "$PROVIDER_DEFS" | sort | while IFS='|' read -r bin method pkg; do
        [ -z "$bin" ] && continue
        printf "  %-12s %-8s %s\n" "$bin" "$method" "$pkg"
    done
    echo ""
    exit 0
}

check_providers() {
    printf "\n${BOLD}Provider status:${RESET}\n\n"
    printf "  ${DIM}%-12s %-10s %-40s %s${RESET}\n" "BINARY" "STATUS" "PATH" "VERSION"
    echo "  ────────── ────────── ──────────────────────────────────────── ───────────────"
    echo "$PROVIDER_DEFS" | sort | while IFS='|' read -r bin method pkg; do
        [ -z "$bin" ] && continue
        local bin_path
        bin_path=$(get_bin_path "$bin")
        if [ -n "$bin_path" ]; then
            local ver
            ver=$(get_version "$bin")
            printf "  %-12s ${GREEN}%-10s${RESET} %-40s %s\n" "$bin" "installed" "$bin_path" "$ver"
        else
            printf "  %-12s ${RED}%-10s${RESET} %-40s %s\n" "$bin" "missing" "-" "-"
        fi
    done
    echo ""
    exit 0
}

# ── Parse args ────────────────────────────────────────────────────────────────
ONLY=""
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run)  DRY_RUN=true; shift ;;
        -p|--parallel) PARALLEL=true; shift ;;
        -l|--list)     list_providers ;;
        -c|--check)    check_providers ;;
        -h|--help)     usage ;;
        -*)            echo "Unknown option: $1"; usage ;;
        *)             ONLY="${ONLY} $1"; shift ;;
    esac
done

# ── Main ──────────────────────────────────────────────────────────────────────
printf "\n${BOLD}🐍 hydra-heads provider updater${RESET}\n"
printf "${DIM}%s${RESET}\n" "$(date '+%Y-%m-%d %H:%M:%S')"
$DRY_RUN && printf "${YELLOW}(dry-run mode — no changes will be made)${RESET}\n"

# One snapshot directory per run, holding the pre-install copy of every shell
# startup file plus, if an installer edits one, that installer's version. Left in
# place afterwards so the edit can be inspected; it is a handful of small files.
RC_SNAPSHOT_DIR="${TMPDIR:-/tmp}/update-agents-shell-rc-$(date '+%Y%m%d-%H%M%S')-$$"

# Build target list
targets=""
ONLY=$(echo "$ONLY" | xargs)  # trim
if [ -n "$ONLY" ]; then
    for name in $ONLY; do
        def=$(lookup_provider "$name")
        if [ -z "$def" ]; then
            log_fail "unknown provider: $name"
            log_dim "available: $(all_provider_names | tr '\n' ' ')"
            exit 1
        fi
        targets="${targets} ${name}"
    done
else
    targets=$(all_provider_names | tr '\n' ' ')
fi
targets=$(echo "$targets" | xargs)

count=$(echo "$targets" | wc -w | tr -d ' ')
printf "${DIM}Updating %s provider(s): %s${RESET}\n" "$count" "$targets"

if $PARALLEL; then
    log_info "Running updates in parallel..."
    pids=""
    for name in $targets; do
        update_provider "$name" &
        pids="${pids} $!"
    done
    for pid in $pids; do
        wait "$pid" || true
    done
else
    for name in $targets; do
        update_provider "$name" || true
    done
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
printf "${BOLD}━━━ Summary ━━━${RESET}\n"
UPDATED=$(echo "$UPDATED" | xargs)
SKIPPED=$(echo "$SKIPPED" | xargs)
FAILED=$(echo "$FAILED" | xargs)
[ -n "$UPDATED" ] && printf "  ${GREEN}✓ Updated:${RESET} %s\n" "$UPDATED"
[ -n "$SKIPPED" ] && printf "  ${YELLOW}○ Skipped:${RESET} %s\n" "$SKIPPED"
[ -n "$FAILED" ]  && printf "  ${RED}✗ Failed:${RESET}  %s\n" "$FAILED"
echo ""

# Exit non-zero if anything failed
[ -z "$FAILED" ]
