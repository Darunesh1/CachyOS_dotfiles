#!/usr/bin/env bash
#
# MyArch installer -- takes a fresh Arch + Hyprland box to a working setup.
#
# Every stage asks first and can be skipped. Stages are idempotent: re-running
# detects existing correct state and reports it rather than redoing the work.
#
#   ./install.sh              interactive install
#   ./install.sh --check      audit only, change nothing
#   ./install.sh --dry-run    print what would happen, change nothing
#   ./install.sh --yes        accept every prompt
#
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$HOME/.config-backup-$TIMESTAMP"

ASSUME_YES=0
DRY_RUN=0
CHECK_ONLY=0

# Filled in as we go, read by the stage 10 summary.
BACKUP_MADE=0
SKIPPED_STAGES=()
SKIPWORKTREE_FILES=()

# ═══════════════════════════════════════════════════════════════════════════
# Output helpers
# ═══════════════════════════════════════════════════════════════════════════

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
    C_RESET=; C_BOLD=; C_DIM=; C_RED=; C_GREEN=; C_YELLOW=; C_BLUE=; C_CYAN=
fi

step() { printf '\n%s══ %s ══%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"; }
ok()   { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
info() { printf '  %s·%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
warn() { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf '  %s✗%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
note() { printf '    %s%s%s\n' "$C_DIM" "$*" "$C_RESET"; }
die()  { err "$*"; exit 1; }

# ask <prompt> [default]   default is "y" (Y/n) or "n" (y/N)
ask() {
    local prompt="$1" default="${2:-y}" hint reply
    [[ "$default" == "y" ]] && hint="[Y/n]" || hint="[y/N]"

    if (( ASSUME_YES )); then
        printf '  %s?%s %s %s %sy (--yes)%s\n' \
            "$C_YELLOW" "$C_RESET" "$prompt" "$hint" "$C_DIM" "$C_RESET"
        return 0
    fi
    # No tty to read from (piped into bash): fall back to the default.
    if [[ ! -t 0 ]]; then
        printf '  %s?%s %s %s %s%s (no tty)%s\n' \
            "$C_YELLOW" "$C_RESET" "$prompt" "$hint" "$C_DIM" "$default" "$C_RESET"
        [[ "$default" == "y" ]]
        return
    fi

    while true; do
        printf '  %s?%s %s %s ' "$C_YELLOW" "$C_RESET" "$prompt" "$hint"
        read -r reply || { echo; return 1; }
        reply="${reply:-$default}"
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     warn "Please answer y or n." ;;
        esac
    done
}

# run <cmd...>  -- the single choke point for everything that mutates the system
run() {
    if (( DRY_RUN )); then
        printf '    %s[dry-run]%s %s\n' "$C_DIM" "$C_RESET" "$*"
        return 0
    fi
    "$@"
}

# Same, for things that need a shell (redirections, pipelines).
run_sh() {
    if (( DRY_RUN )); then
        printf '    %s[dry-run]%s %s\n' "$C_DIM" "$C_RESET" "$*"
        return 0
    fi
    bash -c "$*"
}

skip_stage() { SKIPPED_STAGES+=("$1"); info "Skipped."; }

# Read a package manifest: strip comments, blanks and trailing comments.
read_manifest() {
    sed -E 's/[[:space:]]*#.*$//; /^[[:space:]]*$/d; s/^[[:space:]]+|[[:space:]]+$//g' "$1"
}

usage() {
    cat <<'USAGE'
MyArch installer

Usage: ./install.sh [OPTIONS]

Options:
  --check      Run only the final audit (stage 10) and exit. Changes nothing.
               Exits non-zero if anything is missing, so it works in a
               one-liner. Use this later to diagnose a broken setup.
  --dry-run    Print every command that would mutate the system, run none.
  --yes, -y    Accept every prompt. Implies --noconfirm for pacman.
  --help, -h   This message.

Stages (each is prompted and skippable):
   1. Packages          official repo packages from packages/pacman.txt
   2. AUR               AUR helper + packages/aur.txt
   3. Backup            move conflicting configs aside, write a restore script
   4. Symlinks          link configs into ~/.config, create runtime dirs
   5. Zsh               ~/.zshenv, history, zinit pre-warm, chsh
   6. Paths             rewrite the two files that hardcode a username
   7. Theme             pick a wallpaper and run wallust
   8. Services          gcr-ssh-agent, swaync mask, scx_lavd, GPU monitor, NM check interval,
                        login screen scale, Caps/Num Lock popups
   9. Extras            ocr-snipper (ALT+X), the nvim config, Lutris game-performance prefix
  10. Check             audit what is actually in place, then summarise
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)     CHECK_ONLY=1 ;;
        --dry-run)   DRY_RUN=1 ;;
        --yes|-y)    ASSUME_YES=1 ;;
        --help|-h)   usage; exit 0 ;;
        *)           usage >&2; die "Unknown option: $1" ;;
    esac
    shift
done

# Config directories linked from the repo into the user's XDG config directory.
LINK_DIRS=(hypr waybar kitty rofi wallust swaync zsh)
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"

# ═══════════════════════════════════════════════════════════════════════════
# Preflight -- not skippable
# ═══════════════════════════════════════════════════════════════════════════

preflight() {
    [[ $EUID -ne 0 ]] || die "Do not run this as root. It installs into \$HOME, and sudo is used only where it is actually needed."
    command -v pacman >/dev/null || die "pacman not found. This installer is for Arch Linux and its derivatives."
    command -v git    >/dev/null || die "git not found. Install it first: sudo pacman -S git"
    [[ -f "$REPO/hypr/hyprland.lua" ]] || die "This does not look like the MyArch repo: $REPO"

    printf '%s\n' "$C_BOLD"
    cat <<'BANNER'
   __  __        _             _
  |  \/  |_   _ / \   _ __ ___| |__
  | |\/| | | | / _ \ | '__/ __| '_ \
  | |  | | |_| / ___ \| | | (__| | | |
  |_|  |_|\__, /_/   \_\_|  \___|_| |_|
          |___/
BANNER
    printf '%s' "$C_RESET"

    info "Repo:   $REPO"
    info "Home:   $HOME"
    info "Shell:  ${SHELL:-unknown}"
    (( DRY_RUN )) && warn "DRY RUN -- nothing will be modified."
    echo
    note "Ten stages, each asked about individually:"
    note "  1 packages   2 aur       3 backup    4 symlinks  5 zsh"
    note "  6 paths      7 theme     8 services  9 extras   10 check"
    echo

    ask "Ready to begin?" y || { info "Nothing done."; exit 0; }
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 1. Packages
# ═══════════════════════════════════════════════════════════════════════════

stage_packages() {
    step "1/10  Official packages"

    local manifest="$REPO/packages/pacman.txt"
    [[ -f "$manifest" ]] || { warn "packages/pacman.txt not found; skipping."; return; }

    local wanted=() missing=() p
    mapfile -t wanted < <(read_manifest "$manifest")
    info "${#wanted[@]} packages listed in packages/pacman.txt"

    for p in "${wanted[@]}"; do
        pacman -Qq -- "$p" &>/dev/null || missing+=("$p")
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        ok "All present already."
        return
    fi

    warn "${#missing[@]} missing:"
    printf '      %s\n' "${missing[@]}" | column -c 76 2>/dev/null || printf '      %s\n' "${missing[@]}"

    if ! ask "Install them with pacman?" y; then
        skip_stage "packages"
        return
    fi

    local pacman_args=(-S --needed)
    (( ASSUME_YES )) && pacman_args+=(--noconfirm)
    run sudo pacman "${pacman_args[@]}" "${missing[@]}" \
        && ok "Packages installed." \
        || warn "pacman exited non-zero -- some packages may be missing. Stage 10 will tell you which."
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 2. AUR
# ═══════════════════════════════════════════════════════════════════════════

detect_aur_helper() {
    local h
    for h in yay paru; do
        command -v "$h" >/dev/null && { echo "$h"; return 0; }
    done
    return 1
}

bootstrap_yay() {
    info "No AUR helper found. yay can be built from the AUR itself."
    note "Needs base-devel and a few minutes."
    ask "Bootstrap yay now?" y || return 1

    local tmp
    tmp="$(mktemp -d)"
    local pacman_args=(-S --needed base-devel git)
    (( ASSUME_YES )) && pacman_args+=(--noconfirm)
    run sudo pacman "${pacman_args[@]}" || return 1
    run git clone https://aur.archlinux.org/yay-bin.git "$tmp/yay-bin" || return 1
    if (( DRY_RUN )); then
        printf '    %s[dry-run]%s cd %s/yay-bin && makepkg -si\n' "$C_DIM" "$C_RESET" "$tmp"
    else
        ( cd "$tmp/yay-bin" && makepkg -si $( ((ASSUME_YES)) && echo --noconfirm ) ) || return 1
    fi
    rm -rf "$tmp"
    command -v yay >/dev/null
}

stage_aur() {
    step "2/10  AUR packages"

    local manifest="$REPO/packages/aur.txt"
    [[ -f "$manifest" ]] || { warn "packages/aur.txt not found; skipping."; return; }

    local wanted=() missing=() p helper
    mapfile -t wanted < <(read_manifest "$manifest")
    for p in "${wanted[@]}"; do
        pacman -Qq -- "$p" &>/dev/null || missing+=("$p")
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        ok "All present already."
        return
    fi

    warn "${#missing[@]} missing: ${missing[*]}"
    note "awww is the wallpaper daemon -- without it the wallpaper cycle and all"
    note "dynamic theming are dead. wallust generates every colour file."

    if ! helper="$(detect_aur_helper)"; then
        if bootstrap_yay; then
            helper=yay
        else
            warn "No AUR helper. Install these yourself: ${missing[*]}"
            skip_stage "aur"
            return
        fi
    fi
    info "Using $helper"

    if ! ask "Install with $helper?" y; then
        skip_stage "aur"
        return
    fi

    local args=(-S --needed)
    (( ASSUME_YES )) && args+=(--noconfirm)
    run "$helper" "${args[@]}" "${missing[@]}" \
        && ok "AUR packages installed." \
        || warn "$helper exited non-zero. Stage 10 will report what is still missing."
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 3. Backup
# ═══════════════════════════════════════════════════════════════════════════

# True when <path> is already the symlink we would create pointing at <target>.
is_correct_link() {
    local path="$1" target="$2"
    [[ -L "$path" ]] && [[ "$(readlink -f -- "$path")" == "$(readlink -f -- "$target")" ]]
}

# Move <path> into the backup dir, mirroring its position relative to $HOME so
# the tree stays readable and restoring is a plain mv back.
backup_item() {
    local path="$1" rel dest

    [[ -e "$path" || -L "$path" ]] || return 0

    rel="${path#"$HOME"/}"
    dest="$BACKUP_DIR/$rel"

    run mkdir -p "$(dirname "$dest")"
    run mv -- "$path" "$dest"
    run_sh "printf '%s\n' ${rel@Q} >> ${BACKUP_DIR@Q}/manifest.txt"
    BACKUP_MADE=1
    ok "Backed up ~/$rel"
}

write_restore_script() {
    (( BACKUP_MADE )) || return 0
    if (( DRY_RUN )); then
        printf '    %s[dry-run]%s write %s/restore.sh\n' "$C_DIM" "$C_RESET" "$BACKUP_DIR"
        return 0
    fi

    cat > "$BACKUP_DIR/restore.sh" <<'RESTORE_EOF'
#!/usr/bin/env bash
# Undo a MyArch install: remove the symlinks it created and move the originals
# back. Generated by install.sh -- the list comes from manifest.txt, which
# records exactly what was moved aside on that run.
set -euo pipefail

BACKUP="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "$BACKUP/manifest.txt" ]] || { echo "No manifest.txt beside this script." >&2; exit 1; }

echo "Restoring from $BACKUP into $HOME"
while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    src="$BACKUP/$rel"
    dst="$HOME/$rel"
    [[ -e "$src" || -L "$src" ]] || { echo "  ?  missing in backup: $rel"; continue; }

    # Only ever remove a symlink. A real file or directory at the destination
    # was created after the backup and is not ours to delete.
    if [[ -L "$dst" ]]; then
        rm -- "$dst"
    elif [[ -e "$dst" ]]; then
        echo "  !  $dst exists and is not a symlink -- leaving it, backup kept at $src"
        continue
    fi

    mkdir -p "$(dirname "$dst")"
    mv -- "$src" "$dst"
    echo "  ok $rel"
done < "$BACKUP/manifest.txt"

echo
echo "Done. This backup directory can now be deleted."
RESTORE_EOF
    chmod +x "$BACKUP_DIR/restore.sh"
    ok "Restore script: $BACKUP_DIR/restore.sh"
}

stage_backup() {
    step "3/10  Backup existing configs"

    local conflicts=() d path
    for d in "${LINK_DIRS[@]}"; do
        path="$CONFIG_HOME/$d"
        is_correct_link "$path" "$REPO/$d" && continue
        [[ -e "$path" || -L "$path" ]] && conflicts+=("$path")
    done
    # Home-level zsh entry points.
    is_correct_link "$HOME/.zshenv" "$REPO/zsh/.zshenv" || \
        { [[ -e "$HOME/.zshenv" || -L "$HOME/.zshenv" ]] && conflicts+=("$HOME/.zshenv"); }
    for path in "$HOME/.zshrc" "$HOME/.zsh"; do
        [[ -e "$path" || -L "$path" ]] && conflicts+=("$path")
    done

    if [[ ${#conflicts[@]} -eq 0 ]]; then
        ok "Nothing in the way -- either already linked, or not present."
        return
    fi

    warn "${#conflicts[@]} path(s) would be replaced:"
    for path in "${conflicts[@]}"; do
        if [[ -L "$path" ]]; then
            note "$path  ->  $(readlink -- "$path")"
        else
            note "$path  ($([[ -d "$path" ]] && echo directory || echo file))"
        fi
    done
    info "They would move to $BACKUP_DIR, with a restore.sh to put them back."

    if ! ask "Back these up?" y; then
        warn "Without a backup, stage 4 would overwrite them. Skipping backup AND symlinks."
        skip_stage "backup"
        return 1
    fi

    local per_item=1
    ask "Back up all of them without asking each time?" y && per_item=0

    for path in "${conflicts[@]}"; do
        if (( per_item )) && ! ask "  back up $path?" y; then
            warn "Left in place: $path (stage 4 will not overwrite it)"
            continue
        fi
        backup_item "$path"
    done

    write_restore_script
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 4. Symlinks and runtime directories
# ═══════════════════════════════════════════════════════════════════════════

stage_symlinks() {
    step "4/10  Symlinks and directories"

    if ! ask "Link configs into ~/.config and create the runtime directories?" y; then
        skip_stage "symlinks"
        return
    fi

    run mkdir -p "$CONFIG_HOME"

    local d path
    for d in "${LINK_DIRS[@]}"; do
        path="$CONFIG_HOME/$d"
        if is_correct_link "$path" "$REPO/$d"; then
            ok "~/.config/$d already linked"
            continue
        fi
        if [[ -e "$path" && ! -L "$path" ]]; then
            err "~/.config/$d exists and was not backed up -- refusing to overwrite it."
            continue
        fi
        run ln -sfn "$REPO/$d" "$path"
        ok "~/.config/$d -> $REPO/$d"
    done

    # Only uca.xml is linked, never ~/.config/Thunar itself: accels.scm lives
    # beside it and Thunar rewrites that whenever a shortcut changes. Same
    # single-file treatment as ~/.zshenv below.
    run mkdir -p "$CONFIG_HOME/Thunar"
    if is_correct_link "$CONFIG_HOME/Thunar/uca.xml" "$REPO/thunar/uca.xml"; then
        ok "~/.config/Thunar/uca.xml already linked"
    else
        [[ -e "$CONFIG_HOME/Thunar/uca.xml" && ! -L "$CONFIG_HOME/Thunar/uca.xml" ]] \
            && backup_item "$CONFIG_HOME/Thunar/uca.xml"
        run ln -sfn "$REPO/thunar/uca.xml" "$CONFIG_HOME/Thunar/uca.xml"
        write_restore_script
        ok "~/.config/Thunar/uca.xml -> repo (Open Terminal Here)"
    fi

    # Ventoy's own launcher is broken on Wayland and this replaces it.
    #
    # /usr/share/applications/ventoy.desktop runs `ventoygui`, which re-execs
    # itself under pkexec so the GTK3 frontend runs as root. pkexec forwards
    # only DISPLAY, LANG, PATH and XAUTHORITY; XAUTHORITY is unset here, there
    # is no ~/.Xauthority, and xhost authorises exactly one entry,
    # SI:localuser:$USER. root therefore cannot open the display and the window
    # never appears -- /var/log/ventoy.log is not even created.
    #
    # Our entry runs ventoyweb instead, whose privileged half (V2DServer) is
    # headless, so pkexec is fine for it. Same basename as the packaged file on
    # purpose: XDG_DATA_DIRS puts ~/.local/share first, so this one shadows it
    # and rofi shows a single Ventoy row.
    #
    # Generated, not symlinked, because Exec= needs the absolute repo path
    # baked in -- the same reason write_restore_script generates its file.
    local apps_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
    local ventoy_entry="$apps_dir/ventoy.desktop"
    if ! pacman -Qq ventoy-bin >/dev/null 2>&1; then
        warn "ventoy-bin is not installed; skipping the Ventoy launcher."
    else
        run mkdir -p "$apps_dir"
        if [[ -e "$ventoy_entry" ]] && ! grep -q 'ventoy-web\.sh' "$ventoy_entry" 2>/dev/null; then
            backup_item "$ventoy_entry"
        fi
        run chmod +x "$REPO/system/ventoy/ventoy-web.sh"
        if run_sh "sed 's|__REPO__|$REPO|g' '$REPO/system/ventoy/ventoy.desktop' > '$ventoy_entry'"; then
            ok "~/.local/share/applications/ventoy.desktop -> web UI (ventoygui cannot run as root on Wayland)"
        else
            err "failed to write $ventoy_entry"
        fi
    fi

    # swayosd is NOT a symlink, even though swayosd/ now exists in the repo.
    # The folder also holds the style.css wallust writes into it, which the repo
    # does not track; linking the whole directory would silently break the
    # theming, as the old README's advice did. Only config.toml is linked, below
    # -- the same single-file treatment as thunar/uca.xml. Do NOT add swayosd to
    # LINK_DIRS.
    if [[ -L "$CONFIG_HOME/swayosd" ]]; then
        warn "$CONFIG_HOME/swayosd is a symlink (the old README's mistake)."
        if ask "Replace it with a real directory?" y; then
            backup_item "$CONFIG_HOME/swayosd"
            run mkdir -p "$CONFIG_HOME/swayosd"
            write_restore_script
            ok "$CONFIG_HOME/swayosd is now a real directory"
        fi
    else
        run mkdir -p "$CONFIG_HOME/swayosd"
        ok "$CONFIG_HOME/swayosd (real directory, holds wallust's style.css)"
    fi

    # swayosd/config.toml carries min_brightness = 0, which is what lets the Fn
    # brightness-down key reach a black screen. The packaged
    # /etc/xdg/swayosd/config.toml pins it at 5% and is not a pacman backup
    # file, so editing that one would be undone by the next swayosd upgrade.
    # SwayOSD's find_user_config() reads this file INSTEAD of the system one --
    # it does not merge -- which is why ours repeats the other settings.
    if is_correct_link "$CONFIG_HOME/swayosd/config.toml" "$REPO/swayosd/config.toml"; then
        ok "~/.config/swayosd/config.toml already linked"
    else
        [[ -e "$CONFIG_HOME/swayosd/config.toml" && ! -L "$CONFIG_HOME/swayosd/config.toml" ]] \
            && backup_item "$CONFIG_HOME/swayosd/config.toml"
        run ln -sfn "$REPO/swayosd/config.toml" "$CONFIG_HOME/swayosd/config.toml"
        write_restore_script
        ok "~/.config/swayosd/config.toml -> repo (brightness floor 0, not 5%)"
    fi

    # The workspace overview. Quickshell finds configs as named directories under
    # ~/.config/quickshell/, so the directory is linked, not the file. Only the
    # `overview` entry is linked, never ~/.config/quickshell itself, so anything
    # else you put there stays yours.
    run mkdir -p "$CONFIG_HOME/quickshell"
    if is_correct_link "$CONFIG_HOME/quickshell/overview" "$REPO/quickshell/overview"; then
        ok "~/.config/quickshell/overview already linked"
    else
        [[ -e "$CONFIG_HOME/quickshell/overview" && ! -L "$CONFIG_HOME/quickshell/overview" ]] \
            && backup_item "$CONFIG_HOME/quickshell/overview"
        run ln -sfn "$REPO/quickshell/overview" "$CONFIG_HOME/quickshell/overview"
        write_restore_script
        ok "~/.config/quickshell/overview -> repo (3-finger swipe up)"
    fi

    # Directories the scripts write into. awww-cycle.sh spins on an empty shuf
    # without the wallpaper dir; the screenshot binds and screen-record.sh
    # would fail on the other two.
    local dir
    for dir in "$HOME/Pictures/Wallpaper" "$HOME/Pictures/Screenshots" "$HOME/Videos/Recordings"; do
        if [[ -d "$dir" ]]; then
            ok "${dir/#"$HOME"/\~} exists"
        else
            run mkdir -p "$dir"
            ok "created ${dir/#"$HOME"/\~}"
        fi
    done
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 5. Zsh
#
# The load chain is order-sensitive and not obvious:
#
#   ~/.zshenv -> repo zsh/.zshenv   sets ZDOTDIR=$HOME/.config/zsh
#        └─ sources $ZDOTDIR/conf.d/*.zsh in glob order: binds, core, env, prompt
#             └─ core.zsh drives everything and sources .zshrc LAST
#
# So ~/.config/zsh must be linked (stage 4) BEFORE ~/.zshenv means anything.
# ═══════════════════════════════════════════════════════════════════════════

stage_zsh() {
    step "5/10  Zsh"

    if ! ask "Set up the zsh configuration?" y; then
        skip_stage "zsh"
        return
    fi

    # 1. The whole chain hangs off this link existing first.
    if [[ ! -d "$CONFIG_HOME/zsh" ]]; then
        err "~/.config/zsh is missing. Run stage 4 first -- without it \$ZDOTDIR points at nothing"
        err "and zsh loads none of this configuration."
        return
    fi
    ok "~/.config/zsh present (\$ZDOTDIR target)"

    # 2. ~/.zshenv is the one file zsh reads unprompted. Point it straight at
    #    the repo rather than hopping through ~/.config/zsh -- one less link to
    #    break.
    if is_correct_link "$HOME/.zshenv" "$REPO/zsh/.zshenv"; then
        ok "~/.zshenv already linked"
    elif [[ -e "$HOME/.zshenv" && ! -L "$HOME/.zshenv" ]]; then
        err "~/.zshenv exists as a real file and was not backed up -- refusing to overwrite."
    else
        run ln -sfn "$REPO/zsh/.zshenv" "$HOME/.zshenv"
        ok "~/.zshenv -> $REPO/zsh/.zshenv"
    fi

    # 3. ~/.zshrc is redundant here: ZDOTDIR means zsh reads
    #    ~/.config/zsh/.zshrc, and core.zsh sources it explicitly anyway.
    if [[ -L "$HOME/.zshrc" ]]; then
        note "~/.zshrc is a symlink, and redundant -- \$ZDOTDIR already points zsh"
        note "at ~/.config/zsh/.zshrc, which core.zsh sources itself."
        if ask "Remove the redundant ~/.zshrc symlink?" y; then
            run rm -- "$HOME/.zshrc"
            ok "removed ~/.zshrc"
        fi
    elif [[ -e "$HOME/.zshrc" ]]; then
        warn "~/.zshrc is a real file. Leaving it alone -- but note zsh will read it"
        warn "instead of the repo's, because it is found before \$ZDOTDIR is consulted."
    fi

    # 4. core.zsh's deferred-load hook toggles the read bit on .zshrc
    #    (chmod -r / chmod +r). Git does not track it, so a clone -- or a shell
    #    killed mid-defer -- can leave it unreadable and silently unsourced.
    if [[ -r "$REPO/zsh/.zshrc" ]]; then
        ok "zsh/.zshrc is readable"
    else
        run chmod +r "$REPO/zsh/.zshrc"
        ok "restored read permission on zsh/.zshrc (the deferred-load chmod trick)"
    fi

    # 5. HISTFILE lives in ZDOTDIR. core.zsh nags on every single shell if
    #    ~/.zsh_history exists while $HISTFILE does not.
    local histfile="$REPO/zsh/.zsh_history"
    if [[ -f "$histfile" ]]; then
        ok "history file present ($(wc -l < "$histfile" 2>/dev/null || echo 0) lines)"
    elif [[ -f "$HOME/.zsh_history" ]]; then
        warn "~/.zsh_history exists but \$HISTFILE ($histfile) does not."
        note "core.zsh prints a reminder about this on every shell until it is moved."
        if ask "Move ~/.zsh_history into place?" y; then
            run mv -- "$HOME/.zsh_history" "$histfile"
            ok "moved history to \$HISTFILE"
        fi
    else
        run touch "$histfile"
        ok "created empty history file"
    fi

    # 6. A .zcompdump carried in from another machine describes commands that
    #    may not exist here.
    if compgen -G "$REPO/zsh/.zcompdump*" >/dev/null; then
        #    completion.zsh is checked as well as core.zsh: it is now the file that
        #    actually changes when completion behaviour changes, and a dump older
        #    than it describes the old rules.
        local newer_conf=""
        [[ "$REPO/zsh/.zcompdump" -ot "$REPO/zsh/conf.d/core.zsh" ]] && newer_conf="conf.d/core.zsh"
        [[ "$REPO/zsh/.zcompdump" -ot "$REPO/zsh/conf.d/completion.zsh" ]] && newer_conf="conf.d/completion.zsh"
        if [[ -n "$newer_conf" ]]; then
            warn "zsh/.zcompdump is older than $newer_conf -- likely stale."
            if ask "Delete it? (compinit regenerates it on next shell)" y; then
                run_sh "rm -f ${REPO@Q}/zsh/.zcompdump*"
                ok "removed stale completion cache"
            fi
        else
            ok "completion cache looks current"
        fi
    fi

    # 7. plugin.zsh clones zinit on first interactive shell and then fetches 11
    #    plugins over the network. Doing it here means the first real shell is
    #    not a minute-long stall, and failures surface now rather than later.
    local zinit_home="${XDG_DATA_HOME:-$HOME/.local/share}/zinit/zinit.git"
    if [[ -d "$zinit_home/.git" ]]; then
        ok "zinit already installed"
    else
        info "zinit is not installed. zsh/plugin.zsh would clone it on first shell."
        if ask "Install zinit now?" y; then
            run mkdir -p "$(dirname "$zinit_home")"
            run git clone https://github.com/zdharma-continuum/zinit.git "$zinit_home" \
                && ok "zinit installed" \
                || warn "zinit clone failed -- the first interactive shell will retry."
        fi
    fi

    if command -v zsh >/dev/null && [[ -d "$zinit_home/.git" || $DRY_RUN -eq 1 ]]; then
        note "11 plugins are fetched on first launch (autosuggestions, fzf-tab,"
        note "fast-syntax-highlighting, ...). That takes a minute and needs network."
        if ask "Pre-fetch them now, so your first shell starts instantly?" y; then
            if (( DRY_RUN )); then
                printf '    %s[dry-run]%s zsh -i -c exit\n' "$C_DIM" "$C_RESET"
            else
                info "Fetching plugins, please wait..."
                if timeout 300 zsh -i -c exit >/dev/null 2>&1; then
                    ok "plugins fetched"
                else
                    warn "Pre-fetch did not finish cleanly. Not fatal -- the first"
                    warn "interactive shell will finish the job."
                fi
            fi
        fi
    fi

    # 8. chsh needs the account password, so it cannot be silent.
    local zsh_bin
    zsh_bin="$(command -v zsh || true)"
    if [[ -z "$zsh_bin" ]]; then
        warn "zsh is not installed -- none of the above takes effect until it is."
    elif [[ "${SHELL:-}" == "$zsh_bin" ]]; then
        ok "zsh is already your login shell"
    else
        info "Login shell is ${SHELL:-unknown}, not $zsh_bin."
        if ask "Change it with chsh? (asks for your password; applies at next login)" y; then
            run chsh -s "$zsh_bin" \
                && ok "login shell changed -- log out and back in" \
                || warn "chsh failed. Run it yourself: chsh -s $zsh_bin"
        fi
    fi

    # Report, do not fix: which prompt engine will actually run.
    if command -v starship >/dev/null; then
        ok "prompt: starship"
        [[ -f "${XDG_CONFIG_HOME:-$HOME/.config}/starship/starship.toml" ]] \
            || note "No starship.toml -- stock defaults. This repo does not ship one."
    elif [[ -r /usr/share/zsh-theme-powerlevel10k/powerlevel10k.zsh-theme ]]; then
        ok "prompt: powerlevel10k"
        [[ -f "$HOME/.p10k.zsh" || -f "$REPO/zsh/.p10k.zsh" ]] \
            || note "No .p10k.zsh -- p10k will run its configuration wizard on first shell."
    else
        warn "prompt: neither starship nor powerlevel10k found; you get the zsh default."
    fi
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 6. Per-user path rewrite
#
# Two files point at the wallpaper by absolute path, and neither format expands
# $HOME: rofi's .rasi has no variable expansion, and hyprlock's path key is
# taken literally. On any account other than the one this repo was written on,
# both silently show nothing.
# ═══════════════════════════════════════════════════════════════════════════

WALLPAPER_LINK="$HOME/Pictures/Wallpaper/current_wallpaper"
HARDCODED_FILES=("rofi/themes/launcher.rasi" "hypr/hyprlock.conf")

paths_need_rewrite() {
    local f
    for f in "${HARDCODED_FILES[@]}"; do
        grep -q "$WALLPAPER_LINK" "$REPO/$f" || return 0
    done
    return 1
}

stage_paths() {
    step "6/10  Per-user paths"

    if ! paths_need_rewrite; then
        ok "Both files already point at $WALLPAPER_LINK"
        return
    fi

    warn "These hardcode a different user's home directory:"
    local f
    for f in "${HARDCODED_FILES[@]}"; do
        note "$f: $(grep -oE '/[^"[:space:]]*current_wallpaper' "$REPO/$f" | head -1)"
    done
    info "They would be rewritten to $WALLPAPER_LINK"

    if ! ask "Rewrite them?" y; then
        warn "Left as-is. Your wallpaper will not show on the lock screen or in the"
        warn "rofi launcher until these two point at your own home directory."
        skip_stage "paths"
        return
    fi

    for f in "${HARDCODED_FILES[@]}"; do
        run sed -i -E "s|/[^\"[:space:]]*/Pictures/Wallpaper|$HOME/Pictures/Wallpaper|g" "$REPO/$f"
        ok "rewrote $f"
    done

    # These are tracked files, so the rewrite shows up as a permanent local diff.
    warn "This edits tracked files -- git status is now dirty, and a future pull"
    warn "of these two files will conflict."
    if ask "Tell git to ignore your local changes to them? (--skip-worktree)" y; then
        for f in "${HARDCODED_FILES[@]}"; do
            if run_sh "cd ${REPO@Q} && git update-index --skip-worktree ${f@Q}"; then
                SKIPWORKTREE_FILES+=("$f")
                ok "git will ignore local changes to $f"
            fi
        done
        note "To undo later:"
        note "  cd $REPO && git update-index --no-skip-worktree ${HARDCODED_FILES[*]}"
    fi
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 7. Theme generation
#
# wallust writes generated files that are gitignored, so a fresh clone has none of
# them. hyprlock.conf does `source = ...hyprlock-colors.conf`, and a missing
# source file is a hard error -- hyprlock will not start.
# ═══════════════════════════════════════════════════════════════════════════

WALLUST_TARGETS=(
    "$CONFIG_HOME/hypr/hyprlock-colors.conf"
    "$CONFIG_HOME/hypr/config/wallust.lua"
    "$CONFIG_HOME/kitty/kitty-theme.conf"
    "$CONFIG_HOME/swayosd/style.css"
    "$CONFIG_HOME/swaync/style.css"
    "$CONFIG_HOME/waybar/style/wallust.css"
    "$CONFIG_HOME/zsh/wallust-colors.zsh"
    "$CONFIG_HOME/rofi/themes/colours.rasi"
)

find_wallpapers() {
    find "$HOME/Pictures/Wallpaper" -maxdepth 1 -type f \
        \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \) 2>/dev/null | sort
}

stage_theme() {
    step "7/10  Theme generation"

    if ! command -v wallust >/dev/null; then
        warn "wallust is not installed -- cannot generate colours."
        warn "hyprlock will fail to start without ~/.config/hypr/hyprlock-colors.conf."
        skip_stage "theme"
        return
    fi

    local images=()
    mapfile -t images < <(find_wallpapers)

    if [[ ${#images[@]} -eq 0 ]]; then
        warn "No images in ~/Pictures/Wallpaper."
        note "Without at least one, awww-cycle.sh spins on an empty shuf and"
        note "hyprlock has no colour file to source -- which is a hard error."
        if ask "Copy images in from another directory now?" y; then
            local src
            printf '  %s?%s Source directory: ' "$C_YELLOW" "$C_RESET"
            read -r src || src=""
            src="${src/#\~/$HOME}"
            if [[ -d "$src" ]]; then
                run_sh "find ${src@Q} -maxdepth 1 -type f \\( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \\) -exec cp -n {} ${HOME@Q}/Pictures/Wallpaper/ \;"
                mapfile -t images < <(find_wallpapers)
                ok "${#images[@]} image(s) now in ~/Pictures/Wallpaper"
            else
                err "Not a directory: $src"
            fi
        fi
    fi

    if [[ ${#images[@]} -eq 0 ]]; then
        err "Still no wallpapers. Add one to ~/Pictures/Wallpaper and re-run:"
        err "  wallust run ~/Pictures/Wallpaper/<image>"
        skip_stage "theme"
        return
    fi

    # Prefer whatever current_wallpaper already points at, so re-running does
    # not silently change the user's theme.
    local chosen=""
    if [[ -e "$WALLPAPER_LINK" ]]; then
        chosen="$(readlink -f -- "$WALLPAPER_LINK")"
        info "Using the current wallpaper: $(basename "$chosen")"
    elif [[ ${#images[@]} -gt 0 ]]; then
        chosen="${images[0]}"
        info "Using $(basename "$chosen") (${#images[@]} available; the cycle script"
        info "picks a new one every 200s once Hyprland is running)"
    fi

    if ! ask "Run wallust to generate the colour files?" y; then
        warn "Skipping. hyprlock will not start until these exist."
        skip_stage "theme"
        return
    fi

    if [[ ! -f "$chosen" ]]; then
        err "Selected wallpaper is not a regular file: $chosen"
        skip_stage "theme"
        return
    fi

    run ln -sfn "$chosen" "$WALLPAPER_LINK"
    if run wallust run "$chosen"; then
        ok "wallust ran"
    else
        err "wallust failed."
        return
    fi

    local t missing=0
    for t in "${WALLUST_TARGETS[@]}"; do
        if (( DRY_RUN )); then continue; fi
        if [[ -s "$t" ]]; then
            ok "${t/#"$HOME"/\~}"
        else
            err "${t/#"$HOME"/\~} was not written"
            missing=1
        fi
    done
    if (( missing )); then
        warn "Check ~/.config/wallust/wallust.toml -- a target directory may be missing."
    fi
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 8. Systemd user units
# ═══════════════════════════════════════════════════════════════════════════

stage_services() {
    step "8/10  Systemd user units"

    if ! command -v systemctl >/dev/null; then
        warn "systemctl not found; skipping."
        return
    fi

    if ! ask "Configure the two user units this setup depends on?" y; then
        skip_stage "services"
        return
    fi

    # hypr/config/variables.lua points SSH_AUTH_SOCK at $XDG_RUNTIME_DIR/gcr/ssh.
    # gnome-keyring no longer serves an ssh-agent, so without this socket
    # `ssh-add -l` just says "Error connecting to agent".
    if systemctl --user is-active --quiet gcr-ssh-agent.socket 2>/dev/null; then
        ok "gcr-ssh-agent.socket already active"
    else
        info "SSH_AUTH_SOCK points at \$XDG_RUNTIME_DIR/gcr/ssh, served by this socket."
        run systemctl --user enable --now gcr-ssh-agent.socket \
            && ok "gcr-ssh-agent.socket enabled" \
            || warn "Could not enable it -- is the gcr package installed?"
    fi

    # swaync is started from autostart.lua. Left unmasked, D-Bus activates a
    # second copy at login which fails against the bus name the first already
    # holds, leaving a permanently failed unit.
    if [[ "$(systemctl --user is-enabled swaync.service 2>/dev/null)" == "masked" ]]; then
        ok "swaync.service already masked"
    else
        info "swaync is started by autostart.lua; the unit must be masked or D-Bus"
        info "activates a duplicate that fails and stays failed."
        run systemctl --user mask swaync.service \
            && ok "swaync.service masked" \
            || warn "Could not mask swaync.service."
    fi

    setup_scx_loader
    setup_gpu_monitor
    setup_nm_connectivity
    setup_greeter
    setup_swayosd_backend
    setup_archiver
    setup_thunar_view
    setup_sddm
    setup_oomd
    setup_disk_swap
    return 0
}

# systemd-oomd killed the whole Hyprland session twice (28 and 29 Sep 2026)
# because zram swap passed 90% and Arch's default ManagedOOMSwap=kill treats
# that as an emergency. It is not, when swap IS compressed RAM. See
# system/README.md for the journal lines and the reasoning.
# Three files, and all three are needed -- any one alone is a no-op that looks
# like a fix. See system/README.md for the journal lines and the ownership rule
# that forces this shape.
#
#   user-.slice   ManagedOOMSwap=auto + ManagedOOMMemoryPressure=auto
#                 (stop monitoring from a ROOT-owned cgroup)
#   user@.service ManagedOOMMemoryPressure=kill 80%
#                 (monitor from a USER-owned cgroup instead, same limit)
#   compositor    ManagedOOMPreference=avoid
#                 (only respected because the monitor above shares its owner)
OOMD_SLICE_DROPIN="/etc/systemd/system/user-.slice.d/90-no-swap-kill.conf"
OOMD_MANAGER_DROPIN="/etc/systemd/system/user@.service.d/90-oom.conf"
OOMD_COMPOSITOR_DROPIN="$CONFIG_HOME/systemd/user/wayland-wm@hyprland.desktop.service.d/90-oom.conf"

setup_oomd() {
    local slice_src="$REPO/system/oomd/90-no-swap-kill.conf"
    local mgr_src="$REPO/system/oomd/90-user-manager-oom.conf"
    local comp_src="$REPO/system/oomd/90-compositor-oom.conf"
    [[ -f "$slice_src" && -f "$mgr_src" && -f "$comp_src" ]] || return 0

    if cmp -s "$slice_src" "$OOMD_SLICE_DROPIN" \
    && cmp -s "$mgr_src" "$OOMD_MANAGER_DROPIN" \
    && cmp -s "$comp_src" "$OOMD_COMPOSITOR_DROPIN"; then
        ok "oomd drop-ins installed (desktop is a last-resort kill candidate)"
        return 0
    fi

    info "systemd-oomd killed this whole Hyprland session twice (28/29 Sep 2026)."
    info "Two rules did it: a swap-percentage check that is meaningless when swap"
    info "is zram, and memory-pressure monitoring from a root-owned slice, where"
    info "the compositor's request not to be killed is silently ignored."
    info "This turns off the first, moves the second to user@.service so the"
    info "request IS honoured, and marks the compositor as avoid."
    if ! ask "Install the three oomd drop-ins?" y; then
        warn "Skipped -- the session can still be killed outright."
        return 0
    fi

    run sudo install -Dm644 "$slice_src" "$OOMD_SLICE_DROPIN" \
        || { warn "Could not install $OOMD_SLICE_DROPIN"; return 0; }
    run sudo install -Dm644 "$mgr_src" "$OOMD_MANAGER_DROPIN" \
        || { warn "Could not install $OOMD_MANAGER_DROPIN"; return 0; }
    run install -Dm644 "$comp_src" "$OOMD_COMPOSITOR_DROPIN" \
        || { warn "Could not install $OOMD_COMPOSITOR_DROPIN"; return 0; }

    run sudo systemctl daemon-reload
    run systemctl --user daemon-reload
    # Restarting oomd is safe: it holds no state, it only watches cgroups.
    run sudo systemctl restart systemd-oomd \
        && ok "oomd drop-ins installed and active" \
        || warn "Installed, but systemd-oomd did not restart -- applies at the next boot."

    # Measured: `systemctl --user daemon-reload` writes user.oomd_avoid onto the
    # running compositor's cgroup straight away -- no logout required.
    info "Confirm the protection is real (not just configured):  ./install.sh --check"
}

# zram alone is not swap: it is RAM. Without a disk swapfile, "out of memory"
# on this 8 GB laptop means out of memory, which is how oomd got provoked.
setup_disk_swap() {
    local script="$REPO/system/swap/setup-swapfile.sh"
    [[ -x "$script" ]] || return 0

    if swapon --show=NAME --noheadings 2>/dev/null | grep -qv zram; then
        ok "disk swap active ($(swapon --show=NAME,SIZE --noheadings 2>/dev/null | grep -v zram | tr -s ' ' | tr '\n' ' '))"
        return 0
    fi

    info "The only swap here is zram, which lives inside RAM. A low-priority"
    info "swapfile on disk gives the machine somewhere real to put cold pages."
    info "It goes on its own @swap subvolume so snapper never snapshots it."
    if ! ask "Create an 8 GiB disk swapfile?" y; then
        warn "Skipped -- zram remains the only swap."
        return 0
    fi

    run sudo "$script" \
        && ok "disk swapfile active at priority 10 (zram stays at 100)" \
        || warn "setup-swapfile.sh failed; see its output above."
}

# Login screen: SDDM with qylock's pixel-hollowknight theme. Two separate
# steps, because they carry very different risk -- installing a theme changes
# nothing until the display manager is switched, and switching the display
# manager badly means the next boot has no login screen at all. greetd and
# noctalia-greeter stay installed so the rollback is one command.
SDDM_THEME="pixel-hollowknight"
SDDM_THEME_DIR="/usr/share/sddm/themes/$SDDM_THEME"

setup_sddm() {
    command -v sddm >/dev/null || return 0

    if [[ -d "$SDDM_THEME_DIR" ]]; then
        ok "SDDM theme $SDDM_THEME installed"
    else
        info "The qylock $SDDM_THEME theme is not installed (~39 MB, fetched with a"
        info "sparse clone rather than the project's full 1.13 GB repository)."
        if ask "Fetch and install it?" y; then
            run "$REPO/sddm/install-theme.sh" "$SDDM_THEME" \
                && ok "$SDDM_THEME installed" \
                || warn "Could not install the theme."
        else
            skip_stage "sddm-theme"
        fi
    fi

    if systemctl is-enabled --quiet sddm.service 2>/dev/null; then
        ok "sddm is the login manager"
        return 0
    fi

    info "greetd is still the login manager. Switching takes effect at the next"
    info "reboot, and if it goes wrong the way back is a text console"
    info "(${C_BOLD}Ctrl+Alt+F2${C_RESET}) and:"
    info "  sudo systemctl disable sddm && sudo systemctl enable greetd && sudo reboot"
    info "Try the theme first, without switching anything:"
    info "  sddm-greeter-qt6 --test-mode --theme $SDDM_THEME_DIR"
    ask "Switch the login manager from greetd to sddm?" n || { skip_stage "sddm-switch"; return 0; }

    run sudo systemctl disable greetd.service \
        && run sudo systemctl enable sddm.service \
        && ok "sddm enabled, greetd disabled -- applies at the next reboot" \
        || warn "Could not switch the login manager."
    return 0
}

# Thumbnails and the image preview pane. These are xfconf keys -- per-user
# state, like the archive handler above, so they are set here rather than being
# tracked as a config file. The thumbnails themselves need `tumbler`; these keys
# only decide whether Thunar asks for them.
setup_thunar_view() {
    command -v xfconf-query >/dev/null || return 0

    local preview
    preview=$(xfconf-query -c thunar -p /misc-image-preview-mode 2>/dev/null)
    if [[ "$preview" == THUNAR_IMAGE_PREVIEW_MODE_EMBEDDED ]]; then
        ok "Thunar image preview enabled"
        return 0
    fi

    info "Thunar can show the selected image in a side pane and draw thumbnails"
    info "instead of generic icons."
    ask "Turn on the image preview pane and thumbnails?" y || { skip_stage "thunar-view"; return 0; }

    # ONLY_LOCAL rather than ALWAYS: it covers the internal disk and the USB
    # drive under /run/media, without a future network mount pulling files over
    # the wire just to draw icons.
    run xfconf-query -c thunar -p /misc-image-preview-mode -n -t string -s THUNAR_IMAGE_PREVIEW_MODE_EMBEDDED
    run xfconf-query -c thunar -p /last-image-preview-visible -n -t bool -s true
    run xfconf-query -c thunar -p /misc-thumbnail-mode -n -t string -s THUNAR_THUMBNAIL_MODE_ONLY_LOCAL
    ok "Thunar image preview + thumbnails on"
    command -v tumblerd >/dev/null || command -v /usr/lib/tumbler-1/tumblerd >/dev/null \
        || warn "tumbler is not installed, so no thumbnail will ever be generated."
    return 0
}

# Right-click "Extract Here" comes from thunar-archive-plugin, but DOUBLE-click
# needs xarchiver to be the registered default for each archive type. xdg-mime
# writes ~/.config/mimeapps.list, which is per-user state rather than repo
# config, so it is set here instead of being tracked as a file.
ARCHIVE_MIMES=(
    application/zip
    application/x-7z-compressed
    application/vnd.rar
    application/gzip
    application/x-tar
    application/x-xz
    application/zstd
    application/x-bzip2
)

setup_archiver() {
    command -v xarchiver >/dev/null || return 0
    command -v xdg-mime  >/dev/null || return 0

    if [[ "$(xdg-mime query default application/zip 2>/dev/null)" == "xarchiver.desktop" ]]; then
        ok "xarchiver opens archives by default"
        return 0
    fi

    info "xarchiver is installed but is not the default for archives, so"
    info "double-clicking a .zip does nothing useful."
    ask "Make xarchiver the default for zip/7z/rar/tar/gz/xz/zst/bz2?" y \
        || { skip_stage "archiver"; return 0; }

    run xdg-mime default xarchiver.desktop "${ARCHIVE_MIMES[@]}" \
        && ok "xarchiver set as the archive handler" \
        || warn "Could not set the archive handler."
    return 0
}

# Caps Lock / Num Lock popups. swayosd-server (autostart.lua) only draws the
# popup; the keys themselves are read from /dev/input by this system service,
# which a user session has no permission to do. Volume and brightness work
# without it because those are Hyprland binds calling swayosd-client.
setup_swayosd_backend() {
    command -v swayosd-libinput-backend >/dev/null || return 0

    if systemctl is-enabled --quiet swayosd-libinput-backend.service 2>/dev/null; then
        ok "swayosd-libinput-backend.service enabled"
        return 0
    fi

    info "Caps Lock and Num Lock show no popup: the key-watching half of SwayOSD"
    info "is a system service and is not enabled."
    ask "Enable swayosd-libinput-backend.service?" y || { skip_stage "swayosd-backend"; return 0; }

    run sudo systemctl enable --now swayosd-libinput-backend.service \
        && ok "swayosd-libinput-backend.service enabled" \
        || warn "Could not enable swayosd-libinput-backend.service."
    return 0
}

# Login screen: greetd + noctalia-greeter (the CachyOS Hyprland default). Left
# alone it guesses 1.5x scale on this panel, so everything on it looks zoomed
# in. greetd/greeter.toml pins it to 1x like the desktop. It is copied, not
# symlinked: the greeter runs as its own user and cannot read $HOME.
GREETER_SRC="$REPO/greetd/greeter.toml"
GREETER_DST="/var/lib/noctalia-greeter/greeter.toml"

# Scale the greeter used at this boot, e.g. "1.00" -- from the journal, which,
# unlike $GREETER_DST, is readable without root.
greeter_scale() {
    # `|| true`: with no greeter log this boot the grep finds nothing, the
    # pipeline fails under `set -o pipefail`, and the caller's assignment would
    # abort the script. Empty output is a valid answer -- stage_check has a
    # branch for it.
    journalctl -b -t noctalia-greeter-compositor 2>/dev/null \
        | grep -o 'eDP-[0-9]* scale=[0-9.]*' | tail -1 | sed 's/.*scale=//' || true
}

setup_greeter() {
    [[ -x /usr/bin/noctalia-greeter-session ]] || return 0

    local scale
    scale="$(greeter_scale)"
    if [[ "$scale" == "1.00" ]]; then
        ok "login screen at 100% scale"
        return 0
    fi

    info "The login screen (noctalia-greeter) draws everything at ${C_BOLD}${scale:-?}x${C_RESET}"
    info "scale, so it looks zoomed in. $GREETER_DST can pin it to 1x."
    ask "Install the repo's greeter.toml (the old one is backed up)?" y || { skip_stage "greeter"; return 0; }

    if sudo test -f "$GREETER_DST" && ! sudo cmp -s "$GREETER_SRC" "$GREETER_DST"; then
        run sudo cp -a "$GREETER_DST" "$GREETER_DST.bak.$(date +%Y%m%d-%H%M%S)" \
            && ok "backed up the old $GREETER_DST"
    fi
    run sudo install -o greeter -g greeter -m 0640 "$GREETER_SRC" "$GREETER_DST" \
        && ok "installed $GREETER_DST (applies at the next login screen)" \
        || warn "Could not install $GREETER_DST."
    return 0
}

# NetworkManager re-tests the internet only every 300 s by default. The waybar
# network module already asks for a re-check every 30 s itself (no sudo), so
# this is optional: it tightens NM's own timer for other readers (nm-applet).
NM_CONN_SRC="$REPO/packages/NetworkManager/30-connectivity-interval.conf"
NM_CONN_DST="/etc/NetworkManager/conf.d/30-connectivity-interval.conf"

setup_nm_connectivity() {
    command -v NetworkManager >/dev/null || return 0

    if cmp -s "$NM_CONN_SRC" "$NM_CONN_DST"; then
        ok "NetworkManager connectivity check every 60 s"
        return 0
    fi

    info "Optional: NetworkManager re-tests the internet only every 5 minutes. The"
    info "waybar Wi-Fi icon already re-checks every 30 s itself; this also speeds"
    info "up NM's own timer (e.g. for nm-applet)."
    ask "Set NetworkManager's check interval to 60 s?" n || { skip_stage "nm-connectivity"; return 0; }

    run sudo install -Dm644 "$NM_CONN_SRC" "$NM_CONN_DST" \
        && run sudo systemctl reload NetworkManager \
        && ok "connectivity check every 60 s" \
        || warn "Could not install $NM_CONN_DST."
    return 0
}

# waybar's GPU module runs intel_gpu_top, which needs CAP_PERFMON to read the
# GPU counters. A file capability is lost whenever intel-gpu-tools upgrades
# (pacman replaces the binary), so a pacman hook re-applies it every time.
GPU_HOOK_SRC="$REPO/packages/hooks/intel-gpu-top-perfmon.hook"
GPU_HOOK_DST="/etc/pacman.d/hooks/intel-gpu-top-perfmon.hook"

gpu_top_capable() { getcap /usr/bin/intel_gpu_top 2>/dev/null | grep -q cap_perfmon; }

setup_gpu_monitor() {
    command -v intel_gpu_top >/dev/null || return 0

    if gpu_top_capable && cmp -s "$GPU_HOOK_SRC" "$GPU_HOOK_DST"; then
        ok "intel_gpu_top has CAP_PERFMON, pacman hook in place"
        return 0
    fi

    info "waybar's GPU module needs intel_gpu_top to have CAP_PERFMON; without it"
    info "the module stays blank. A pacman hook keeps it across package updates."
    ask "Grant it and install the hook?" y || { skip_stage "gpu-monitor"; return 0; }

    run sudo install -Dm644 "$GPU_HOOK_SRC" "$GPU_HOOK_DST" \
        && ok "installed $GPU_HOOK_DST" \
        || warn "Could not install the pacman hook."
    run sudo setcap cap_perfmon+ep /usr/bin/intel_gpu_top \
        && ok "intel_gpu_top: cap_perfmon+ep" \
        || warn "setcap failed."
    return 0
}

# sched-ext scheduler for Game Mode. CachyOS's power-profiles-daemon switches
# the running scx scheduler to its Gaming mode on the performance profile and
# back to Auto on balanced -- but only if scx_loader is running one. Starting
# one on demand needs polkit auth_admin every time, so run scx_lavd from boot
# in Auto mode, as the CachyOS wiki recommends for gaming.
SCX_CONFIG="/etc/scx_loader/config.toml"

scx_running() { scxctl get 2>/dev/null | grep -qv 'no scx scheduler'; }

setup_scx_loader() {
    command -v scx_loader >/dev/null || return 0

    if scx_running; then
        ok "sched-ext scheduler running: $(scxctl get 2>/dev/null)"
        return 0
    fi

    info "No sched-ext scheduler is running. Game Mode switches scx_lavd to its"
    info "Gaming mode through the performance profile, which needs it running."
    ask "Run scx_lavd from boot (Auto mode) via scx_loader?" y || { skip_stage "scx"; return 0; }

    if [[ -f "$SCX_CONFIG" ]] && grep -qE '^[[:space:]]*default_sched[[:space:]]*=' "$SCX_CONFIG"; then
        ok "$SCX_CONFIG already names a scheduler -- leaving it as is"
    else
        local backup_note
        [[ -f "$SCX_CONFIG" ]] && backup_note="(existing file kept as $SCX_CONFIG.bak)" || backup_note=""
        run_sh "sudo mkdir -p /etc/scx_loader && { [ ! -f ${SCX_CONFIG@Q} ] || sudo cp ${SCX_CONFIG@Q} ${SCX_CONFIG@Q}.bak; } && printf '%s\n' 'default_sched = \"scx_lavd\"' 'default_mode = \"Auto\"' | sudo tee ${SCX_CONFIG@Q} >/dev/null" \
            && ok "wrote $SCX_CONFIG $backup_note" \
            || { warn "Could not write $SCX_CONFIG."; return 0; }
    fi

    run sudo systemctl enable --now scx_loader.service \
        && ok "scx_loader enabled" \
        || warn "Could not enable scx_loader.service."
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 9. External repos
#
# Both live in their own repositories rather than being vendored here, so they
# stay independently updatable.
# ═══════════════════════════════════════════════════════════════════════════

OCR_REPO="https://github.com/Darunesh1/ocr-snipper.git"
OCR_BRANCH="master"          # `main` holds only a README; the code is on master
OCR_SRC="$HOME/.local/src/ocr-snipper"
OCR_BIN="$HOME/.local/bin/ocr-snipper"

NVIM_REPO="https://github.com/Darunesh1/my_nvim.git"
NVIM_DIR="$HOME/.config/nvim"

# leptess binds Tesseract through bindgen, so libclang is a build-time
# requirement on top of the OCR libraries themselves. main.rs initialises
# Tesseract with "eng": the language list is a hard requirement, not a hint, so
# without /usr/share/tessdata/eng.traineddata every run fails at init with
# "Tesseract initialization failed". notify-send reports the result.
#
# English only. The upstream source used to ask for "eng+tam", which made the
# Tamil data mandatory for every snip regardless of what was on screen; that is
# gone as of ocr-snipper 38a80f4, and tesseract-data-tam is no longer needed
# here. A binary built before that commit still demands it -- the audit row
# below detects exactly that case, because the dependency lives in the compiled
# string and nothing on this side can see it otherwise.
OCR_DEPS=(clang tesseract tesseract-data-eng leptonica libnotify)
OCR_TESSDATA=(/usr/share/tessdata/eng.traineddata)

# True when cargo actually runs. `command -v cargo` is not enough: the rustup
# package ships a /usr/bin/cargo shim that fails until a toolchain is set.
rust_ready() { cargo --version >/dev/null 2>&1; }

install_ocr_snipper() {
    info "ALT+X is bound to $OCR_BIN, which is not part of this repo."
    note "It is a small Rust program: slurp a region, grim it, OCR it with"
    note "Tesseract, put the text on the clipboard."

    local missing=() d
    for d in "${OCR_DEPS[@]}"; do
        pacman -Qq -- "$d" &>/dev/null || missing+=("$d")
    done
    command -v rustup >/dev/null || rust_ready || missing+=(rustup)

    # Dependencies first, even when the binary exists: a built binary without
    # the English tessdata is just as dead as no binary.
    if [[ ${#missing[@]} -gt 0 ]]; then
        warn "Dependencies missing: ${missing[*]}"
        if ask "Install them?" y; then
            local args=(-S --needed)
            (( ASSUME_YES )) && args+=(--noconfirm)
            run sudo pacman "${args[@]}" "${missing[@]}" || { err "Dependency install failed."; return 1; }
        else
            skip_stage "ocr-snipper"
            return 0
        fi
    fi

    if [[ -x "$OCR_BIN" ]]; then
        ok "already installed at ${OCR_BIN/#"$HOME"/\~}"
        ask "Rebuild it from the latest source?" n || return 0
    else
        ask "Build and install it?" y || { skip_stage "ocr-snipper"; return 0; }
    fi

    if ! rust_ready; then
        info "rustup is installed but has no default toolchain, so cargo cannot run."
        if ask "Install the stable toolchain now? (rustup default stable, ~1 GB)" y; then
            run rustup default stable || warn "rustup failed."
        fi
    fi
    if ! rust_ready && (( ! DRY_RUN )); then
        err "No working Rust toolchain. Run 'rustup default stable', then re-run this stage."
        return 1
    fi

    if [[ -d "$OCR_SRC/.git" ]]; then
        run_sh "cd ${OCR_SRC@Q} && git fetch --quiet origin ${OCR_BRANCH@Q} && git checkout --quiet ${OCR_BRANCH@Q} && git pull --quiet" \
            || warn "Could not update the existing checkout; building what is there."
    else
        run mkdir -p "$(dirname "$OCR_SRC")"
        run git clone --branch "$OCR_BRANCH" "$OCR_REPO" "$OCR_SRC" \
            || { err "Clone failed."; return 1; }
    fi

    info "Building (first build pulls crates and compiles bindgen -- a few minutes)..."
    if run_sh "cd ${OCR_SRC@Q} && cargo build --release"; then
        run install -Dm755 "$OCR_SRC/target/release/ocr-snipper" "$OCR_BIN"
        ok "installed ${OCR_BIN/#"$HOME"/\~} -- ALT+X is live"
        note "~/.local/bin is already on PATH via zsh/conf.d/env.zsh."
    else
        err "Build failed. ALT+X stays inert; nothing else is affected."
        return 1
    fi
}

install_nvim_config() {
    info "The neovim config lives in its own repo: $NVIM_REPO"

    if [[ -d "$NVIM_DIR/.git" ]]; then
        local origin
        origin="$(git -C "$NVIM_DIR" remote get-url origin 2>/dev/null || echo unknown)"
        ok "~/.config/nvim is already a git checkout of $origin"
        return 0
    fi

    ask "Clone it into ~/.config/nvim?" y || { skip_stage "nvim"; return 0; }

    if [[ -e "$NVIM_DIR" ]]; then
        warn "~/.config/nvim already exists."
        ask "Back it up and replace it?" y || return 0
        backup_item "$NVIM_DIR"
        write_restore_script
    fi

    run git clone "$NVIM_REPO" "$NVIM_DIR" \
        && ok "~/.config/nvim cloned (plugins install on first nvim launch)" \
        || err "Clone failed."
}

# Lutris 0.5.22 keeps its config in its data dir when ~/.config/lutris does
# not exist -- which is the case here.
lutris_system_yml() {
    if [[ -d "${XDG_CONFIG_HOME:-$HOME/.config}/lutris" ]]; then
        echo "${XDG_CONFIG_HOME:-$HOME/.config}/lutris/system.yml"
    else
        echo "${XDG_DATA_HOME:-$HOME/.local/share}/lutris/system.yml"
    fi
}

# CachyOS wiki: put game-performance in Lutris's Command prefix. While a game
# runs it holds the performance profile (so scx Gaming mode too) and inhibits
# idle; the previous profile comes back when the game exits.
setup_lutris_prefix() {
    command -v lutris >/dev/null || return 0
    command -v game-performance >/dev/null || return 0

    local yml
    yml="$(lutris_system_yml)"
    if grep -qE '^[[:space:]]+prefix_command:' "$yml" 2>/dev/null; then
        ok "Lutris command prefix already set: $(sed -nE 's/^[[:space:]]+prefix_command:[[:space:]]*//p' "$yml")"
        return 0
    fi

    info "Lutris: every game can launch through CachyOS's game-performance wrapper."
    ask "Set Lutris's global command prefix to game-performance?" y || { skip_stage "lutris"; return 0; }

    if [[ ! -f "$yml" ]]; then
        run mkdir -p "$(dirname "$yml")"
        run_sh "printf 'system:\n  prefix_command: game-performance\n' > ${yml@Q}"
    elif grep -qE '^system:' "$yml"; then
        run sed -i '/^system:/a\  prefix_command: game-performance' "$yml"
    else
        run_sh "printf 'system:\n  prefix_command: game-performance\n' >> ${yml@Q}"
    fi
    ok "Lutris command prefix: game-performance (${yml/#"$HOME"/\~})"
}

stage_extras() {
    step "9/10  Extras"

    if ask "Install the ALT+X OCR snipper?" y; then
        install_ocr_snipper || true
    else
        skip_stage "ocr-snipper"
    fi

    echo
    install_nvim_config || true

    echo
    setup_lutris_prefix || true
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# 10. Final check and summary
#
# Deliberately independent of what the install run did: it re-inspects the
# system from scratch, so it is equally useful months later as
# `./install.sh --check` when something has stopped working.
# ═══════════════════════════════════════════════════════════════════════════

N_OK=0; N_MISSING=0; N_WARN=0; N_SKIP=0

group() { printf '\n  %s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }

# row <OK|MISSING|SKIPPED|WARN> <label> [detail]
row() {
    local status="$1" label="$2" detail="${3:-}" color tag
    case "$status" in
        OK)      color="$C_GREEN";  tag="  OK   "; N_OK=$((N_OK + 1)) ;;
        MISSING) color="$C_RED";    tag="MISSING"; N_MISSING=$((N_MISSING + 1)) ;;
        SKIPPED) color="$C_DIM";    tag="SKIPPED"; N_SKIP=$((N_SKIP + 1)) ;;
        WARN|*)  color="$C_YELLOW"; tag=" WARN  "; N_WARN=$((N_WARN + 1)) ;;
    esac
    printf '    %s[%s]%s %-34s %s%s%s\n' \
        "$color" "$tag" "$C_RESET" "$label" "$C_DIM" "$detail" "$C_RESET"
}

check_manifest() {
    local file="$1" label="$2"
    [[ -f "$file" ]] || { row WARN "$label" "manifest not found"; return; }

    local wanted=() missing=() p
    mapfile -t wanted < <(read_manifest "$file")
    for p in "${wanted[@]}"; do
        pacman -Qq -- "$p" &>/dev/null || missing+=("$p")
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        row OK "$label" "${#wanted[@]}/${#wanted[@]} installed"
    else
        row MISSING "$label" "${#missing[@]} missing: ${missing[*]}"
    fi
}

stage_check() {
    step "10/10  Final check"
    info "Auditing what is actually in place -- not what this run did."

    # ── Packages ────────────────────────────────────────────────────────────
    group "Packages"
    check_manifest "$REPO/packages/pacman.txt" "official repo packages"
    check_manifest "$REPO/packages/aur.txt"    "AUR packages"

    # ── Binaries ────────────────────────────────────────────────────────────
    # Commands the configs call directly. Package presence does not guarantee
    # these, and each failure is a specific dead feature.
    group "Runtime binaries"
    local b why
    while IFS='|' read -r b why; do
        [[ -n "$b" ]] || continue
        if command -v "$b" >/dev/null; then
            row OK "$b" "$why"
        else
            row MISSING "$b" "$why"
        fi
    done <<'BINARIES'
awww|wallpaper daemon (autostart, cycle script)
wallust|generates every colour file
swayosd-server|volume/brightness OSD
swaync|notifications
rofimoji|emoji picker (SUPER+.)
cliphist|clipboard history (SUPER+V)
wf-recorder|screen recording (SUPER+SHIFT+P)
grim|screenshots
slurp|region select
powerprofilesctl|power profile menu (SUPER+SHIFT+G)
checkupdates|waybar custom/updates
intel_gpu_top|waybar custom/gpu
fd|file finder (SUPER+SHIFT+E)
jq|window switcher (SUPER+Tab)
udiskie|removable media automount
xarchiver|archive manager (Thunar Extract Here)
zip|creating .zip archives; unzip alone only extracts
create_ap|Wi-Fi hotspot (SUPER+CTRL+H), from linux-wifi-hotspot
nm-applet|network tray icon (autostart)
blueman-applet|bluetooth tray icon (autostart)
notify-send|notifications from scripts and ocr-snipper
BINARIES

    # ── Symlinks ────────────────────────────────────────────────────────────
    group "Config links"
    local d path
    for d in "${LINK_DIRS[@]}"; do
        path="$CONFIG_HOME/$d"
        if is_correct_link "$path" "$REPO/$d"; then
            row OK "~/.config/$d" "-> repo"
        elif [[ -L "$path" ]]; then
            row MISSING "~/.config/$d" "links elsewhere: $(readlink -- "$path")"
        elif [[ -e "$path" ]]; then
            row MISSING "~/.config/$d" "exists but is not a link into the repo"
        else
            row MISSING "~/.config/$d" "absent"
        fi
    done
    # tumblerd is not on $PATH -- it is D-Bus activated from /usr/lib/tumbler-1.
    if [[ -x /usr/lib/tumbler-1/tumblerd ]]; then
        row OK "tumbler" "thumbnail service installed"
    else
        row MISSING "tumbler" "no thumbnails will ever be generated in Thunar"
    fi
    if [[ -f "$HOME/.local/share/icons/wallust-papirus/index.theme" ]]; then
        row OK "folder icon theme" "wallust-papirus -> $(readlink "$HOME/.local/share/icons/wallust-papirus/64x64/places/folder.svg" 2>/dev/null | sed -E 's|.*/folder-([a-z]+)\.svg|\1|')"
    else
        row MISSING "folder icon theme" "run scripts/theme/folder-colors.sh (or change the wallpaper)"
    fi

    # Linked on its own, not with its directory -- see stage 4.
    if is_correct_link "$CONFIG_HOME/Thunar/uca.xml" "$REPO/thunar/uca.xml"; then
        row OK "~/.config/Thunar/uca.xml" "-> repo"
    elif [[ -e "$CONFIG_HOME/Thunar/uca.xml" ]]; then
        row MISSING "~/.config/Thunar/uca.xml" "not a link into the repo; Open Terminal Here may still call exo-open"
    else
        row MISSING "~/.config/Thunar/uca.xml" "absent; Thunar has no Open Terminal Here"
    fi

    # Existence proves nothing: a stale Exec= path or a missing ventoyweb both
    # fail silently from rofi, so check the whole chain. The packaged entry runs
    # ventoygui, which cannot open a root window on Wayland (see stage 4).
    local ventoy_entry="${XDG_DATA_HOME:-$HOME/.local/share}/applications/ventoy.desktop"
    local ventoy_exec
    if ! pacman -Qq ventoy-bin >/dev/null 2>&1; then
        row MISSING "ventoy launcher" "ventoy-bin not installed"
    elif [[ ! -f "$ventoy_entry" ]]; then
        row WARN "ventoy launcher" "no override; rofi runs the packaged ventoygui, which dies as root on Wayland"
    elif ! command -v ventoyweb >/dev/null; then
        row WARN "ventoy launcher" "ventoyweb missing from PATH; reinstall ventoy-bin"
    else
        ventoy_exec=$(sed -n 's/^Exec=kitty .*--hold \(.*\)$/\1/p' "$ventoy_entry")
        if [[ -n "$ventoy_exec" && -x "$ventoy_exec" ]]; then
            row OK "ventoy launcher" "web UI on 127.0.0.1:24680; the GTK GUI cannot open a root window on Wayland"
        else
            row WARN "ventoy launcher" "Exec= points at '${ventoy_exec:-?}', which is not executable; rerun ./install.sh"
        fi
    fi

    # This one must NOT be a symlink -- see stage 4.
    if [[ -L "$CONFIG_HOME/swayosd" ]]; then
        row MISSING "$CONFIG_HOME/swayosd" "is a symlink; must be a real directory"
    elif [[ -d "$CONFIG_HOME/swayosd" ]]; then
        row OK "$CONFIG_HOME/swayosd" "real directory (correct)"
    else
        row MISSING "$CONFIG_HOME/swayosd" "absent; wallust cannot write style.css"
    fi

    # Ask the config SwayOSD would actually read, not just whether our file is
    # linked. The packaged /etc/xdg/swayosd/config.toml pins min_brightness at
    # 5%, and find_user_config() returns the first file it finds, so a missing
    # link means the Fn brightness key silently stops at 4800 of 96000 again.
    # Note swayosd-server only reads this at startup -- restart it after a change.
    local osd_min
    if [[ -f "$CONFIG_HOME/swayosd/config.toml" ]]; then
        osd_min=$(sed -n 's/^[[:space:]]*min_brightness[[:space:]]*=[[:space:]]*\([0-9]\+\).*/\1/p' \
            "$CONFIG_HOME/swayosd/config.toml" | tail -1)
    else
        osd_min=$(sed -n 's/^[[:space:]]*min_brightness[[:space:]]*=[[:space:]]*\([0-9]\+\).*/\1/p' \
            /etc/xdg/swayosd/config.toml 2>/dev/null | tail -1)
    fi
    if [[ "$osd_min" == "0" ]] && is_correct_link "$CONFIG_HOME/swayosd/config.toml" "$REPO/swayosd/config.toml"; then
        row OK "brightness floor" "min_brightness=0; the Fn key reaches a black screen, 5% restored on wake"
    elif [[ -n "$osd_min" ]]; then
        row WARN "brightness floor" "min_brightness=${osd_min}% is in effect; the Fn key cannot reach 0 -- rerun ./install.sh"
    else
        row WARN "brightness floor" "no min_brightness set anywhere; SwayOSD falls back to its built-in default"
    fi

    # Notification sounds. swaync plays nothing itself; every sound is a `scripts`
    # entry running notify-sound.sh, and each link in that chain fails silently: a
    # script that lost its execute bit, a player that is gone, a sound file that does
    # not exist, or a config that no longer parses. All look identical to "no sound".
    local ns_why=""
    if ! jq -e '.scripts | length > 0' "$REPO/swaync/config.json" >/dev/null 2>&1; then
        ns_why="swaync/config.json has no scripts block (or does not parse)"
    elif [[ ! -x "$REPO/swaync/notify-sound.sh" ]]; then
        ns_why="swaync/notify-sound.sh is missing or not executable"
    elif ! command -v pw-play >/dev/null; then
        ns_why="pw-play is not installed (pipewire)"
    else
        local ns_name
        while read -r ns_name; do
            [[ -f "/usr/share/sounds/freedesktop/stereo/${ns_name}.oga" ]] \
                || { ns_why="sound '${ns_name}' not found in /usr/share/sounds/freedesktop/stereo (sound-theme-freedesktop)"; break; }
        done < <(jq -r '.scripts[].exec | capture("notify-sound.sh (?<n>[a-z0-9-]+)") | .n' "$REPO/swaync/config.json")
    fi
    # The Snooze/Dismiss buttons are a second chain: config entry -> notify-actions.sh ->
    # notify-send and busctl. Same silent failure (no buttons, nothing logged).
    if [[ -z "$ns_why" ]]; then
        if [[ ! -x "$REPO/swaync/notify-actions.sh" ]]; then
            ns_why="swaync/notify-actions.sh is missing or not executable (no Snooze/Dismiss buttons)"
        elif ! jq -e '.scripts | any(.[]; .exec | test("notify-actions.sh"))' "$REPO/swaync/config.json" >/dev/null 2>&1; then
            ns_why="no swaync script calls notify-actions.sh (no Snooze/Dismiss buttons)"
        elif ! jq -e '.scripts | to_entries | (map(.key) | index("actions-self")) < (map(.key) | index("kclock-timer"))' "$REPO/swaync/config.json" >/dev/null 2>&1; then
            ns_why="the actions-self entry must come before the entries that call notify-actions.sh, or its own popup retriggers it"
        fi
    fi
    if [[ -z "$ns_why" ]]; then
        row OK "notification sounds" "swaync scripts -> notify-sound.sh -> pw-play (silent under Do Not Disturb except critical); notify-actions.sh gives timer/reminder buttons"
    else
        row WARN "notification sounds" "$ns_why"
    fi

    # The update badge's click. Each link fails silently: a script that lost its execute
    # bit makes the click open a terminal that closes at once, a click still pointing at
    # the old `kitty -e sudo pacman -Syu` closes after the update and skips AUR, and a
    # missing signal leaves the badge stale for an hour after updating.
    local up_why="" up_cfg="$REPO/waybar/config.jsonc" up_sig
    up_sig=$(grep -oE 'SIGNAL=[0-9]+' "$REPO/waybar/scripts/run-update.sh" 2>/dev/null | cut -d= -f2)
    if [[ ! -x "$REPO/waybar/scripts/run-update.sh" ]]; then
        up_why="waybar/scripts/run-update.sh is missing or not executable"
    elif ! grep -q 'scripts/run-update.sh' "$up_cfg"; then
        up_why="the updates click in waybar/config.jsonc does not run run-update.sh (the window would close at once and AUR is skipped)"
    elif [[ -z "$up_sig" ]] || ! grep -qE "\"signal\":[[:space:]]*${up_sig}\b" "$up_cfg"; then
        up_why="custom/updates has no \"signal\" matching SIGNAL in run-update.sh (the badge stays stale after an update)"
    fi
    if [[ -z "$up_why" ]]; then
        row OK "update script" "badge click -> run-update.sh: pacman + AUR, stays open until Enter, refreshes the badge (signal ${up_sig})"
    else
        row WARN "update script" "$up_why"
    fi

    # Prism V3, the native plugin. OPT-IN: a flag file turns it on, and a plugin that
    # was built for another Hyprland refuses to load, so the swipe silently falls back
    # to Quickshell and nobody knows why it feels different. Say so here.
    local pn_flag="$CONFIG_HOME/hypr/prism-native" pn_so="$REPO/hypr/plugins/prism/build/prism.so"
    local pn_built pn_running
    if [[ ! -f "$REPO/hypr/config/prism_native.lua" ]]; then
        row WARN "prism native plugin" "hypr/config/prism_native.lua is missing; input.lua requires it"
    elif command -v luac >/dev/null && ! luac -p "$REPO/hypr/config/prism_native.lua" 2>/dev/null; then
        row WARN "prism native plugin" "hypr/config/prism_native.lua has a syntax error; the swipe falls back to the old path"
    elif [[ -f "$pn_flag" && ! -x "$REPO/hypr/scripts/overview/prism-build.sh" ]]; then
        row WARN "prism native plugin" "hypr/scripts/overview/prism-build.sh is missing or not executable; the plugin will not load or rebuild"
    elif [[ ! -f "$pn_flag" ]]; then
        row OK "prism native plugin" "off (opt-in); the Quickshell Prism is live. Enable: make -C hypr/plugins/prism, then touch ~/.config/hypr/prism-native"
    elif [[ ! -f "$pn_so" ]]; then
        row WARN "prism native plugin" "opted in but not built; run: make -C $REPO/hypr/plugins/prism (Quickshell is used meanwhile)"
    else
        pn_built=$(readelf -p .prism_abi "$pn_so" 2>/dev/null | sed -nE 's/^[[:blank:]]*\[[[:blank:]]*0\][[:blank:]]*([^[:blank:]]+)[[:blank:]]*$/\1/p')
        pn_running=$(Hyprland --version-json 2>/dev/null | jq -r '.abiHash // empty' 2>/dev/null)
        if [[ -z "$pn_built" || -z "$pn_running" ]]; then
            row WARN "prism native plugin" "could not read the plugin or Hyprland ABI; rebuild: $REPO/hypr/scripts/overview/prism-build.sh"
        elif [[ "$pn_built" != "$pn_running" ]]; then
            row WARN "prism native plugin" "built for a different Hyprland (Hyprland updated?); rebuild: $REPO/hypr/scripts/overview/prism-build.sh (it also runs at login). Quickshell is used until then"
        else
            # Opted in and built is not the same as loaded: on 2026-11-24 the plugin silently did
            # not load at login (hl.plugin.load does nothing once the config has been read).
            local pn_loaded
            # `|| true`: grep -c exits 1 on a count of 0, and the audit runs under set -e, so the
            # one case this row exists to catch (not loaded) used to end the whole audit silently.
            pn_loaded=$(hyprctl plugin list 2>/dev/null | grep -c 'Plugin Prism' || true)
            if ! command -v hyprctl >/dev/null || [[ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
                row OK "prism native plugin" "opted in, built for this Hyprland (ABI matches); not in a Hyprland session, so loading was not checked"
            elif [[ "$pn_loaded" -ge 1 ]]; then
                row OK "prism native plugin" "opted in, built for this Hyprland (ABI matches), loaded"
            else
                row WARN "prism native plugin" "opted in and built, but NOT loaded: $(cat "${XDG_RUNTIME_DIR:-/tmp}/prism/load-result" 2>/dev/null || echo 'no answer recorded'). Load with: $REPO/hypr/scripts/overview/prism-build.sh load"
            fi
        fi
    fi

    # Prism's native look follows the power mode through two flag files (see
    # hypr/config/prism_native.lua). The Power Saving flag lives in $XDG_RUNTIME_DIR, so it is gone
    # after a reboot while power-profiles-daemon may still be in power-saver: then the overview
    # would use its full look although the machine is saving power.
    if [[ -f "$pn_flag" ]] && command -v powerprofilesctl >/dev/null; then
        local pn_profile
        pn_profile=$(powerprofilesctl get 2>/dev/null)
        if [[ "$pn_profile" == power-saver && ! -f "${XDG_RUNTIME_DIR:-/tmp}/prism/power-saver" ]]; then
            row WARN "prism power tier" "profile is power-saver but the flag file is missing, so Prism uses its full look. Re-apply with SUPER+SHIFT+G (Power Saving)"
        else
            row OK "prism power tier" "profile $pn_profile; look follows it (lite in Power Saving and Game Mode, full otherwise)"
        fi
    fi

    # The workspace overview is a chain, and any broken link makes the 3-finger
    # swipe silently do nothing: the quickshell binary, the config link, the
    # script the gesture calls, and the gesture itself. Test each, because a
    # present-but-unlinked config looks identical to a working one until you swipe.
    local ov_why=""
    if ! command -v qs >/dev/null; then
        ov_why="quickshell not installed (sudo pacman -S quickshell)"
    elif ! is_correct_link "$CONFIG_HOME/quickshell/overview" "$REPO/quickshell/overview"; then
        ov_why="~/.config/quickshell/overview is not linked into the repo; rerun ./install.sh"
    elif [[ ! -f "$REPO/quickshell/overview/shell.qml" ]]; then
        ov_why="quickshell/overview/shell.qml is missing"
    elif [[ ! -x "$REPO/hypr/scripts/overview/toggle.sh" ]]; then
        ov_why="hypr/scripts/overview/toggle.sh is missing or not executable"
    elif ! grep -vE '^[[:space:]]*--' "$REPO/hypr/config/input.lua" 2>/dev/null | grep -q 'direction[[:space:]]*=[[:space:]]*"up"'; then
        ov_why="no 3-finger swipe-up gesture in hypr/config/input.lua"
    # The callback table form is what lets the cube follow the fingers. The plain
    # `action = function() ... end` form fires once, when the swipe ENDS, and
    # nothing would look broken: the overview would simply appear late again.
    elif ! grep -vE '^[[:space:]]*--' "$REPO/hypr/config/input.lua" 2>/dev/null | grep -qE '^[[:space:]]*finish[[:space:]]*='; then
        ov_why="the swipe gesture in input.lua has no start/update/finish callbacks, so the cube cannot follow your fingers"
    elif ! grep -vE '^[[:space:]]*--' "$REPO/hypr/config/autostart.lua" 2>/dev/null | grep -q 'overview/toggle.sh resident'; then
        ov_why="autostart.lua does not start the resident overview"
    fi
    if [[ -z "$ov_why" ]]; then
        row OK "workspace overview" "3-finger swipe up / SUPER+O; separate quickshell process, cannot take the session down"
    else
        row WARN "workspace overview" "$ov_why"
    fi

    # Prism's resident instance. It is meant to be running except in the two
    # situations toggle.sh calls "lite" (Game Mode on, or memory short), where it
    # is meant to be ABSENT. Either way it is only a problem if what is running
    # does not match what toggle.sh says should be: a missing resident when there is
    # room means every swipe starts late, and a resident during Game Mode is ~140 MiB
    # of anonymous memory held against the game. Asked of the running system.
    local pr_tier pr_pid="" pr_comm=""
    pr_tier=$("$REPO/hypr/scripts/overview/toggle.sh" tier 2>&1 | tr '\n' ' ')
    # `|| true` on both reads: this script runs under `set -e`, and a stale pid file
    # (the resident quit on low memory, or was killed) makes the second `cat` fail,
    # which silently ended the WHOLE audit after the previous row. Found because the
    # audit stopped printing rows partway through.
    pr_pid=$(cat "${XDG_RUNTIME_DIR:-/tmp}/prism/pid" 2>/dev/null || true)
    if [[ "$pr_pid" =~ ^[0-9]+$ ]]; then pr_comm=$(cat "/proc/$pr_pid/comm" 2>/dev/null || true); fi
    if [[ "$pr_tier" == *lite* ]]; then
        if [[ "$pr_comm" == qs ]]; then
            row WARN "prism resident" "running although the tier is lite (${pr_tier% lite *}); run: hypr/scripts/overview/toggle.sh stop"
        else
            row OK "prism resident" "stopped, as it should be: ${pr_tier% lite *}"
        fi
    elif [[ "$pr_comm" == qs ]]; then
        row OK "prism resident" "running (pid $pr_pid), so the swipe can follow your fingers"
    else
        row WARN "prism resident" "not running although there is room; swipes will start late. Run: hypr/scripts/overview/toggle.sh resident"
    fi

    # The three conditions behind "the screen comes back black after a resume".
    # Asked of the running system, because the files being right says nothing
    # if the config was never reloaded.
    #
    # 1. The DPMS argument form. `hl.dsp.dpms("on")` TURNS THE DISPLAY OFF on
    #    this build -- measured -- and lived in after_sleep_cmd from e75ea32
    #    until 059b809's successor. Only the table form is correct, and
    #    `hyprctl dispatch` printing `ok` proves nothing either way.
    # 2. allow_session_lock_restore, without which a dead lock screen can
    #    never be replaced and the session is escapable only by the power key.
    # 3. lid-close.sh starting a second hyprlock, which raced the one hypridle
    #    starts and left one of them "yeeten".
    local dpms_form lock_restore
    # Only real directives, never the comments -- this file documents the bad
    # form on purpose, so grepping the whole file flags itself.
    dpms_form=$(grep -vE '^[[:space:]]*#' "$REPO/hypr/hypridle.conf" 2>/dev/null \
        | grep -c "hl\.dsp\.dpms(\"" || true)
    if (( dpms_form > 0 )); then
        row WARN "resume dpms form" "hypridle.conf uses hl.dsp.dpms(\"...\"), which turns the panel OFF; use {action = \"on\"}"
    elif grep -vE '^[[:space:]]*#' "$REPO/hypr/hypridle.conf" 2>/dev/null \
        | grep -q 'hl\.dsp\.dpms({action = "on"})'; then
        row OK "resume dpms form" "table form {action = \"on\"}; verified against dpmsStatus, not against 'ok'"
    else
        row WARN "resume dpms form" "no dpms-on in after_sleep_cmd; a resume may leave the panel dark"
    fi

    lock_restore=$(timeout 10 hyprctl getoption misc:allow_session_lock_restore 2>/dev/null | awk '/^bool:/{print $2}')
    if [[ "$lock_restore" == "true" ]]; then
        row OK "lock screen rescue" "allow_session_lock_restore on; SUPER+SHIFT+L replaces a dead lock"
    elif [[ -z "$lock_restore" ]]; then
        row SKIPPED "lock screen rescue" "Hyprland not running; cannot read allow_session_lock_restore"
    else
        row WARN "lock screen rescue" "allow_session_lock_restore=$lock_restore; a dead lock screen cannot be replaced -- only the power key escapes"
    fi

    if grep -qE '^[^#]*\bhyprlock\b' "$REPO/hypr/scripts/display/lid-close.sh" 2>/dev/null; then
        row WARN "single lock owner" "lid-close.sh starts hyprlock again; it will race hypridle's and one gets yeeten"
    else
        row OK "single lock owner" "only hypridle's lock_cmd starts hyprlock"
    fi

    # The reset that makes a 0 floor safe to have. Without it, suspending at 0
    # wakes to a black panel.
    if [[ ! -x "$REPO/hypr/scripts/display/brightness-floor.sh" ]] \
        || ! grep -q 'brightness-floor\.sh' "$REPO/hypr/hypridle.conf"; then
        row WARN "brightness reset on wake" "not wired; suspending at 0 brightness would wake to a black screen"
    elif ! pgrep -x hypridle >/dev/null; then
        # The wiring is inert without the daemon. autostart.lua starts it, so a
        # dead hypridle also means no screen lock and no idle suspend at all.
        row WARN "brightness reset on wake" "wired, but hypridle is NOT running; no resume hook, no lock, no idle suspend"
    else
        row OK "brightness reset on wake" "hypridle after_sleep_cmd + 300s on-resume -> brightness-floor.sh"
    fi

    # ── Runtime directories ─────────────────────────────────────────────────
    group "Runtime directories"
    local n
    if [[ -d "$HOME/Pictures/Wallpaper" ]]; then
        n="$(find_wallpapers | wc -l)"
        if [[ "$n" -gt 0 ]]; then
            row OK "~/Pictures/Wallpaper" "$n image(s)"
        else
            row WARN "~/Pictures/Wallpaper" "empty; awww-cycle.sh spins on an empty shuf"
        fi
    else
        row MISSING "~/Pictures/Wallpaper" "absent"
    fi
    for path in "$HOME/Pictures/Screenshots" "$HOME/Videos/Recordings"; do
        [[ -d "$path" ]] && row OK "${path/#"$HOME"/\~}" "" || row MISSING "${path/#"$HOME"/\~}" "absent"
    done

    # ── Zsh ─────────────────────────────────────────────────────────────────
    group "Zsh"
    if is_correct_link "$HOME/.zshenv" "$REPO/zsh/.zshenv"; then
        row OK "~/.zshenv" "-> repo (sets ZDOTDIR)"
    elif [[ -e "$HOME/.zshenv" ]]; then
        row WARN "~/.zshenv" "exists but does not resolve into the repo"
    else
        row MISSING "~/.zshenv" "absent; zsh loads none of this config"
    fi
    [[ -r "$REPO/zsh/.zshrc" ]] \
        && row OK "zsh/.zshrc readable" "" \
        || row MISSING "zsh/.zshrc readable" "chmod +r it; the defer hook left it unreadable"
    [[ -f "$REPO/zsh/.zsh_history" ]] \
        && row OK "\$HISTFILE" "zsh/.zsh_history" \
        || row WARN "\$HISTFILE" "absent; core.zsh nags on every shell"
    [[ -d "${XDG_DATA_HOME:-$HOME/.local/share}/zinit/zinit.git/.git" ]] \
        && row OK "zinit" "installed" \
        || row MISSING "zinit" "plugin.zsh will clone it on first shell"
    if [[ "${SHELL:-}" == "$(command -v zsh 2>/dev/null)" ]]; then
        row OK "login shell" "zsh"
    else
        row WARN "login shell" "${SHELL:-unknown}; run chsh -s \$(command -v zsh)"
    fi
    # Whether completion.zsh is on disk says nothing -- it has to be loaded, and a
    # stale .zcompdump or a rename that breaks the glob order would leave it inert.
    # Ask the live shell instead. `ignore-line` is the marker because it is the one
    # rule nothing else in the stack sets.
    local comp_rules
    comp_rules=$(timeout 60 zsh -i -c 'zstyle -L' 2>/dev/null | grep -c "^zstyle ':completion:" || true)
    if timeout 60 zsh -i -c 'zstyle -L' 2>/dev/null | grep -q 'ignore-line'; then
        row OK "completion rules" "${comp_rules:-?} active; cd dirs-only, ignore-line, fzf-tab previews"
    elif [[ -r "$REPO/zsh/conf.d/completion.zsh" ]]; then
        row WARN "completion rules" "completion.zsh present but not loaded; rm zsh/.zcompdump and retry"
    else
        row MISSING "completion rules" "conf.d/completion.zsh absent; completion falls back to defaults"
    fi

    # Autosuggestions are a separate system from completion -- the dim grey text,
    # not the popup -- and get their own row for the same reason: the custom
    # strategy only exists if conf.d/suggestions.zsh was loaded.
    local strategy
    strategy=$(timeout 60 zsh -i -c 'print $ZSH_AUTOSUGGEST_STRATEGY' 2>/dev/null || true)
    if [[ "$strategy" == *valid_history* && "$strategy" != *completion* ]]; then
        row OK "suggestions" "valid_history only; filtered to what exists in the current directory"
    elif [[ "$strategy" == *completion* ]]; then
        # Not cosmetic: the completion strategy was measured at 150-303 ms per
        # KEYSTROKE, and it only runs on prefixes history does not know.
        row WARN "suggestions" "the completion strategy is back; 150-303 ms per keystroke"
    elif [[ -r "$REPO/zsh/conf.d/suggestions.zsh" ]]; then
        row WARN "suggestions" "suggestions.zsh present but not loaded; check conf.d glob order"
    else
        row MISSING "suggestions" "conf.d/suggestions.zsh absent; stale cd suggestions return"
    fi

    # The suggestion POOL, which is a separate failure from the strategy and the
    # one that actually felt broken: with no history options set, duplicates are
    # never collapsed (1292 lines for 391 unique commands, measured) and nothing
    # typed in another terminal is suggestable until that shell exits. Ask the
    # live shell, because conf.d/history.zsh existing on disk proves nothing.
    local hist_opts
    hist_opts=$(timeout 60 zsh -i -c '
        for o in sharehistory histignorealldups histfindnodups; do
            [[ -o $o ]] && print -n "$o "
        done' 2>/dev/null || true)
    if [[ "$hist_opts" == *sharehistory*histignorealldups*histfindnodups* ]]; then
        row OK "history options" "shared between terminals, duplicates collapsed"
    elif [[ -n "$hist_opts" ]]; then
        row WARN "history options" "only: ${hist_opts% }; conf.d/history.zsh partly applied"
    elif [[ -r "$REPO/zsh/conf.d/history.zsh" ]]; then
        row WARN "history options" "history.zsh present but not loaded; check conf.d glob order"
    else
        row MISSING "history options" "conf.d/history.zsh absent; suggestions see only this shell"
    fi

    if command -v starship >/dev/null; then
        row OK "prompt" "starship"
    elif [[ -r /usr/share/zsh-theme-powerlevel10k/powerlevel10k.zsh-theme ]]; then
        row OK "prompt" "powerlevel10k"
    else
        row WARN "prompt" "neither starship nor p10k; zsh default"
    fi

    # ── Theme ───────────────────────────────────────────────────────────────
    group "Generated theme files"
    local t
    for t in "${WALLUST_TARGETS[@]}"; do
        if [[ -s "$t" ]]; then
            row OK "${t/#"$HOME"/\~}" ""
        elif [[ "$t" == *hyprlock-colors.conf ]]; then
            # hyprlock.conf does `source =` on this. Missing is a hard error.
            row MISSING "${t/#"$HOME"/\~}" "hyprlock will NOT START without this"
        else
            row MISSING "${t/#"$HOME"/\~}" "run: wallust run <wallpaper>"
        fi
    done
    [[ -e "$WALLPAPER_LINK" ]] \
        && row OK "current_wallpaper" "-> $(basename "$(readlink -f -- "$WALLPAPER_LINK")")" \
        || row MISSING "current_wallpaper" "the symlink both hardcoded files point at"

    # ── Paths ───────────────────────────────────────────────────────────────
    group "Per-user paths"
    local f
    for f in "${HARDCODED_FILES[@]}"; do
        if grep -q "$WALLPAPER_LINK" "$REPO/$f"; then
            row OK "$f" "points at your \$HOME"
        else
            row MISSING "$f" "points elsewhere: $(grep -oE '/[^"[:space:]]*current_wallpaper' "$REPO/$f" | head -1)"
        fi
    done

    # ── Services ────────────────────────────────────────────────────────────
    group "Systemd user units"
    if command -v systemctl >/dev/null; then
        systemctl --user is-active --quiet gcr-ssh-agent.socket 2>/dev/null \
            && row OK "gcr-ssh-agent.socket" "active" \
            || row MISSING "gcr-ssh-agent.socket" "ssh-add will fail; SSH_AUTH_SOCK points here"
        [[ "$(systemctl --user is-enabled swaync.service 2>/dev/null)" == "masked" ]] \
            && row OK "swaync.service" "masked (correct)" \
            || row WARN "swaync.service" "not masked; D-Bus will start a duplicate that fails"
    else
        row SKIPPED "systemd units" "systemctl not available"
    fi
    # A system unit, not a user one: it reads /dev/input, which the session cannot.
    if command -v swayosd-libinput-backend >/dev/null; then
        systemctl is-active --quiet swayosd-libinput-backend.service \
            && row OK "swayosd-libinput-backend" "active (Caps/Num Lock popups)" \
            || row WARN "swayosd-libinput-backend" "inactive; Caps/Num Lock show no popup"
    fi
    # ── Out-of-memory protection ────────────────────────────────────────────
    # All three of these were absent when systemd-oomd killed the whole desktop
    # on 28 and 29 Sep 2026. See system/README.md.
    # Two rows, because the config being right and the protection being REAL are
    # different things -- the xattr is the only proof, see system/README.md.
    local oswap opress
    oswap="$(systemctl show user-"$(id -u)".slice -p ManagedOOMSwap --value 2>/dev/null)"
    opress="$(systemctl show "user@$(id -u).service" -p ManagedOOMMemoryPressure --value 2>/dev/null)"
    if [[ "$oswap" == "auto" && "$opress" == "kill" ]]; then
        row OK "oomd rules" "swap-kill off; pressure monitored from user@.service (user-owned)"
    elif [[ "$oswap" == "auto" ]]; then
        row WARN "oomd rules" "swap-kill off, but pressure is not monitored from user@.service (stage 8)"
    else
        row WARN "oomd rules" "swap-kill still on; a full zram can take the whole session down (stage 8)"
    fi
    local compcg="/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/session.slice/wayland-wm@hyprland.desktop.service"
    if [[ ! -d "$compcg" ]]; then
        row SKIPPED "desktop kill-protection" "compositor cgroup not found (not a uwsm Hyprland session?)"
    elif ! command -v getfattr >/dev/null; then
        row SKIPPED "desktop kill-protection" "install attr to verify the avoid flag"
    elif getfattr -d -m 'user.oomd' "$compcg" 2>/dev/null | grep -q 'oomd_avoid'; then
        row OK "desktop kill-protection" "compositor marked avoid; oomd kills an app first"
    else
        row WARN "desktop kill-protection" "no oomd_avoid xattr; log out and back in, then re-check"
    fi
    local diskswap
    # `|| true` on every one of these: the file runs under `set -euo pipefail`,
    # so a pipeline whose first stage finds nothing (no non-zram swap, firefox
    # not running, no `output =` in monitors.lua) fails, and an assignment that
    # fails takes the whole script with it -- silently, mid-audit.
    diskswap="$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | grep -v zram | tr -s ' ' | tr '\n' ' ' || true)"
    if [[ -n "$diskswap" ]]; then
        row OK "disk swap" "$diskswap (zram alone is compressed RAM)"
    else
        row WARN "disk swap" "none; zram is the only swap, so OOM arrives with no warning (stage 8)"
    fi
    local fxcg
    fxcg="$(pgrep -x firefox 2>/dev/null | head -1 || true)"
    if [[ -z "$fxcg" ]]; then
        row SKIPPED "app cgroups" "firefox not running; cannot tell where it would land"
    elif grep -q 'app\.slice' "/proc/$fxcg/cgroup" 2>/dev/null; then
        row OK "app cgroups" "firefox is in its own scope under app.slice"
    else
        row WARN "app cgroups" "firefox shares the compositor's cgroup; oomd can only kill the desktop"
    fi

    if command -v sddm >/dev/null; then
        local dm="greetd"
        systemctl is-enabled --quiet sddm.service 2>/dev/null && dm="sddm"
        if [[ ! -d "$SDDM_THEME_DIR" ]]; then
            row WARN "login manager" "$dm; qylock theme $SDDM_THEME not installed"
        elif [[ "$dm" == sddm ]]; then
            row OK "login manager" "sddm + $SDDM_THEME"
        else
            row WARN "login manager" "theme ready, but greetd is still enabled (stage 8 switches it)"
        fi
    fi
    if [[ -x /usr/bin/noctalia-greeter-session ]]; then
        local gscale
        gscale="$(greeter_scale)"
        if [[ "$gscale" == "1.00" ]]; then
            row OK "login screen scale" "1x"
        elif [[ -z "$gscale" ]]; then
            row SKIPPED "login screen scale" "no greeter log this boot"
        else
            row WARN "login screen scale" "${gscale}x at this boot (zoomed); stage 8 fixes it, applies at next login"
        fi
    fi
    if command -v NetworkManager >/dev/null; then
        cmp -s "$NM_CONN_SRC" "$NM_CONN_DST" \
            && row OK "NM connectivity interval" "60 s" \
            || row OK "NM connectivity interval" "default 300 s (waybar re-checks every 30 s itself)"
    fi
    if command -v intel_gpu_top >/dev/null; then
        if gpu_top_capable; then
            [[ -f "$GPU_HOOK_DST" ]] \
                && row OK "intel_gpu_top CAP_PERFMON" "set, pacman hook keeps it" \
                || row WARN "intel_gpu_top CAP_PERFMON" "set, but no pacman hook; the next update drops it"
        else
            row WARN "intel_gpu_top CAP_PERFMON" "missing; waybar GPU module will be blank"
        fi
    fi
    if command -v scxctl >/dev/null; then
        scx_running \
            && row OK "sched-ext scheduler" "$(scxctl get 2>/dev/null)" \
            || row WARN "sched-ext scheduler" "none running; Game Mode cannot switch to scx Gaming mode"
    fi

    # ── Extras ──────────────────────────────────────────────────────────────
    group "Extras"
    local tessdata_missing=()
    for t in "${OCR_TESSDATA[@]}"; do
        [[ -f "$t" ]] || tessdata_missing+=("$(basename "$t")")
    done
    if [[ ! -x "$OCR_BIN" ]]; then
        if rust_ready; then
            row WARN "ocr-snipper" "not built; ALT+X is inert (optional, stage 9)"
        else
            row WARN "ocr-snipper" "not built, and no Rust toolchain: rustup default stable"
        fi
    elif [[ ${#tessdata_missing[@]} -gt 0 ]]; then
        row WARN "ocr-snipper" "built, but missing ${tessdata_missing[*]}; ALT+X fails"
    elif grep -qa 'eng+tam' "$OCR_BIN" 2>/dev/null; then
        # A binary from before ocr-snipper 38a80f4. The language list is baked
        # into the executable, so this string is the only way to tell, and it
        # matters: that build dies at init unless tesseract-data-tam is also
        # installed. Rebuilding is stage 9.
        row WARN "ocr-snipper" "built from pre-English-only source; rebuild (stage 9) or install tesseract-data-tam"
    else
        row OK "ocr-snipper" "ALT+X works (English)"
    fi
    [[ -d "$NVIM_DIR" ]] \
        && row OK "~/.config/nvim" "present" \
        || row WARN "~/.config/nvim" "not installed (optional)"
    if command -v lutris >/dev/null; then
        grep -qE '^[[:space:]]+prefix_command:[[:space:]]*game-performance' "$(lutris_system_yml)" 2>/dev/null \
            && row OK "Lutris command prefix" "game-performance" \
            || row WARN "Lutris command prefix" "not game-performance (optional, stage 9)"
    fi

    # ── Hardware ────────────────────────────────────────────────────────────
    # Always a reminder: these cannot be verified, only compared.
    group "Hardware-specific (always check by hand)"
    local cfg_out real_out
    cfg_out="$(grep -oE 'output[[:space:]]*=[[:space:]]*"[^"]+"' "$REPO/hypr/config/monitors.lua" | head -1 | grep -oE '"[^"]+"' | tr -d '"' || true)"
    real_out="$(hyprctl monitors 2>/dev/null | awk '/^Monitor/ {print $2; exit}' || true)"
    row WARN "monitors.lua output" "config: ${cfg_out:-?}${real_out:+   detected: $real_out}"

    # Two one-line things stand between "External screen only" and a black
    # screen, and both have silently regressed before.
    #
    # A monitor rule MERGES into the output's existing rule (measured), so a
    # rule that omits `disabled` keeps a switched-off monitor switched off.
    # eDP-1's rule naming `disabled = false` is what makes SUPER+SHIFT+R an
    # unconditional way back; the monitor.removed hook does it automatically.
    if grep -q 'disabled = false' "$REPO/hypr/config/monitors.lua" \
       && grep -q 'hl.on("monitor.removed"' "$REPO/hypr/config/monitors.lua"; then
        row OK "panel rescue" "eDP-1 names disabled=false; monitor.removed reloads"
    elif grep -q 'disabled = false' "$REPO/hypr/config/monitors.lua"; then
        row WARN "panel rescue" "reload recovers, but no monitor.removed hook (stays dark until a keypress)"
    else
        row MISSING "panel rescue" "eDP-1's rule omits disabled; a reload leaves the panel off"
    fi

    # Generated per machine, so absent is normal and only means "never chosen".
    # A malformed file falls back to mirroring silently, hence showing the label.
    local dmode="$HOME/.config/hypr/config/display-mode.lua" dlabel
    if [ ! -e "$dmode" ]; then
        row OK "display mode" "not set; monitors.lua mirrors (the default)"
    elif dlabel=$(grep -oE 'label[[:space:]]*=[[:space:]]*"[^"]+"' "$dmode" 2>/dev/null | head -1 | cut -d'"' -f2) \
         && [ -n "$dlabel" ]; then
        row OK "display mode" "$dlabel (survives reload and reboot)"
    else
        row WARN "display mode" "unparseable; monitors.lua falls back to mirroring"
    fi

    # The blanket reload in set-wallpaper.sh is what discarded the display mode
    # every 200 s. If it comes back, "Extend" silently reverts to "Mirror".
    # grep -v '^[[:space:]]*#' because the comment explaining the removal names
    # the command it removed, and matching that would fail on correct code.
    if grep -v '^[[:space:]]*#' "$REPO/hypr/scripts/wallpaper/set-wallpaper.sh" | grep -q 'hyprctl reload'; then
        row MISSING "wallpaper colour path" "hyprctl reload is back; it resets the display mode every 200 s"
    elif grep -q 'theme-colors.lua' "$REPO/hypr/scripts/wallpaper/set-wallpaper.sh"; then
        row OK "wallpaper colour path" "targeted eval; monitors.lua is not re-evaluated"
    else
        row WARN "wallpaper colour path" "neither a reload nor the targeted eval -- colours may not refresh"
    fi

    # FALLBACK is Hyprland 0.56's headless placeholder when no real monitor is
    # left. Treating it as an attached display makes the menu open an invisible
    # window and makes a lid close do nothing at all.
    if grep -q 'FALLBACK' "$REPO/hypr/scripts/display/display-menu.sh" \
       && grep -q 'FALLBACK' "$REPO/hypr/scripts/display/lid-close.sh"; then
        row OK "FALLBACK filtered" "menu and lid switch ignore the headless placeholder"
    else
        row MISSING "FALLBACK filtered" "a script would mistake the placeholder for a real display"
    fi
    # (No waybar interface row: custom/network auto-detects the Wi-Fi device.)
    return 0
}

print_summary() {
    step "Summary"

    printf '    %s%d OK%s   %s%d missing%s   %s%d warnings%s   %s%d skipped%s\n\n' \
        "$C_GREEN" "$N_OK" "$C_RESET" \
        "$C_RED" "$N_MISSING" "$C_RESET" \
        "$C_YELLOW" "$N_WARN" "$C_RESET" \
        "$C_DIM" "$N_SKIP" "$C_RESET"

    if [[ ${#SKIPPED_STAGES[@]} -gt 0 ]]; then
        warn "Stages you skipped: ${SKIPPED_STAGES[*]}"
        note "Re-run ./install.sh at any time -- completed stages are no-ops."
    fi

    if (( BACKUP_MADE )); then
        info "Your previous configs were moved to:"
        note "$BACKUP_DIR"
        note "Undo everything with:  $BACKUP_DIR/restore.sh"
    fi

    if [[ ${#SKIPWORKTREE_FILES[@]} -gt 0 ]]; then
        info "git is ignoring your local changes to: ${SKIPWORKTREE_FILES[*]}"
        note "Undo with: git update-index --no-skip-worktree ${SKIPWORKTREE_FILES[*]}"
    fi

    echo
    printf '  %sNext:%s\n' "$C_BOLD" "$C_RESET"
    note "1. Set your monitor in hypr/config/monitors.lua"
    note "   (run 'hyprctl monitors' from inside Hyprland to get the name)"
    note "2. Start Hyprland: pick it at your display manager, or 'exec Hyprland' from a TTY"
    if [[ "${SHELL:-}" != "$(command -v zsh 2>/dev/null)" ]]; then
        note "3. Log out and back in for the zsh login shell to take effect"
    fi
    echo
    note "Audit this setup any time with:  ./install.sh --check"
    echo
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# Main
# ═══════════════════════════════════════════════════════════════════════════

main() {
    if (( CHECK_ONLY )); then
        stage_check
        print_summary
        # Non-zero when something is actually missing, so --check is usable in
        # a one-liner. Warnings alone are not a failure.
        if [[ $N_MISSING -eq 0 ]]; then exit 0; else exit 1; fi
    fi

    preflight
    stage_packages
    stage_aur
    if stage_backup; then
        stage_symlinks
    else
        warn "Skipping symlinks too -- nothing was backed up."
        SKIPPED_STAGES+=("symlinks")
    fi
    stage_zsh
    stage_paths
    stage_theme
    stage_services
    stage_extras
    stage_check
    print_summary

    # An install run always succeeds: skipping a stage is a choice, not a
    # failure. Use --check when you want the exit code to mean something.
    exit 0
}

main "$@"
