#!/usr/bin/env bash
# Idempotent dotfiles installer (Brewfile on macOS, pixi on Linux, GNU stow).
# Safe to re-run from any partial state. Each step is a no-op if already
# satisfied.
#
#   1. Install pixi (if missing; used for per-project envs on both OSes)
#   2. Tools: macOS → `brew bundle` from ./Brewfile (CLI + casks + VS Code +
#      go/npm globals); Linux → pixi global install <tools>
#   2d. Terraform via tfenv (default pinned by TF_DEFAULT_VERSION) + tflint via pixi
#   3. Install Claude Code (if `claude` not on PATH)
#   3b. Install Codex CLI (if `codex` not on PATH; official standalone installer)
#   3c. Install Antigravity CLI `agy` (Linux only, official installer; macOS
#       gets it from the Brewfile cask `antigravity-cli`)
#   4. git submodule update --init --recursive (no-op if no submodules)
#   5. Pre-create ~/.config, ~/.local, ~/.claude as REAL dirs (stow folds at
#      file level thanks to .stowrc --no-folding)
#   6. Backup any pre-existing real files that would conflict (timestamped)
#   7. stow -R the OS-appropriate packages
#   8. Install tpm (tmux plugin manager)
#   9. Link ~/work -> $WORK_DIR (only when WORK_DIR is set and exists; the
#      value itself is machine-local, e.g. exported from ~/.bashrc.local)
#
# Usage:
#   ./install.sh                # install / re-stow
#   ./install.sh --uninstall    # stow -D the same packages
#
# Cross-platform: macOS + Linux configs live side by side; the OS is detected
# here and only the relevant packages are stowed.
#
# Homebrew itself is NOT installed by this script (its installer needs an
# interactive sudo) — on a fresh Mac install it first, then re-run.

set -u

DOTFILES_DIR="${DOTFILES_DIR:-$HOME/dotfiles}"
TS="$(date +%Y%m%d-%H%M%S)"

case "$(uname -s)" in
  Darwin) OS_KIND=macos ;;
  Linux)  OS_KIND=linux ;;
  *)      OS_KIND=unknown ;;
esac

# Stow packages: shared set + OS-specific set.
COMMON_PKGS=(claude codex tmux bin kitty nvim starship ssh bat git)
case "$OS_KIND" in
  macos) OS_PKGS=(zsh aerospace ssh-macos) ;;
  linux) OS_PKGS=(bash) ;;        # Linux uses bash; macOS uses zsh
  *)     OS_PKGS=() ;;
esac
STOW_PKGS=("${COMMON_PKGS[@]}" "${OS_PKGS[@]}")

log()  { printf '\033[34m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[32m[ok]\033[0m %s\n' "$*"; }
skip() { printf '\033[90m[skip]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[warn]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[31m[err]\033[0m %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# Download URL $1 to file $2. A bare Linux image may lack curl (pixi is what
# installs it here), so fall back to wget, then python3.
fetch() {
  local url="$1" out="$2"
  if have curl; then
    curl -fsSL "$url" -o "$out"
  elif have wget; then
    wget -qO "$out" "$url"
  elif have python3; then
    python3 -c 'import sys, urllib.request; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])' "$url" "$out"
  else
    err "no downloader: need curl, wget or python3"; return 1
  fi
}

# Download an installer script, then run it as `"$@" <script>`. Unlike
# `curl ... | sh`, a failed download is a failure: piping nothing into sh
# exits 0 and would print a false "[ok]".
run_installer() {
  local url="$1" f rc; shift
  f="$(mktemp)"
  if fetch "$url" "$f" && [ -s "$f" ]; then "$@" "$f"; rc=$?; else rc=1; fi
  rm -f "$f"
  return "$rc"
}

#------------------------------------------------------------------------------
# 1. pixi
#------------------------------------------------------------------------------
# pixi's own installer needs curl or wget. Without either, fetch the static
# musl binary from GitHub releases (the same asset the installer would use).
install_pixi_binary() {
  local arch tmp rc
  [ "$OS_KIND" = linux ] || return 1
  case "$(uname -m)" in
    x86_64|amd64)  arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *) err "pixi: no direct-download fallback for $(uname -m)"; return 1 ;;
  esac
  tmp="$(mktemp -d)"
  fetch "https://github.com/prefix-dev/pixi/releases/latest/download/pixi-${arch}-unknown-linux-musl.tar.gz" "$tmp/pixi.tgz" \
    && tar xzf "$tmp/pixi.tgz" -C "$tmp" \
    && mkdir -p "$HOME/.pixi/bin" \
    && install -m 755 "$tmp/pixi" "$HOME/.pixi/bin/pixi"
  rc=$?
  rm -rf "$tmp"
  return "$rc"
}

ensure_pixi() {
  if have pixi; then
    skip "pixi already installed ($(pixi --version 2>/dev/null))"
  else
    log "Installing pixi"
    if have curl || have wget; then
      run_installer https://pixi.sh/install.sh bash && ok "pixi installed" || warn "pixi install failed"
    else
      warn "neither curl nor wget found; downloading the pixi binary directly"
      install_pixi_binary && ok "pixi installed (binary from GitHub releases)" || warn "pixi install failed"
    fi
  fi
  export PATH="$HOME/.pixi/bin:$PATH"
  # Chicken-and-egg: on a bare box curl comes from pixi, but later steps
  # (stow source build, Claude Code / Codex installers) download things.
  if ! have curl && have pixi; then
    pixi global install curl >/dev/null 2>&1 && ok "curl (pixi global, bootstrap)" \
      || warn "pixi global install curl failed; later downloads fall back to wget/python3"
  fi
}

#------------------------------------------------------------------------------
# 2a. macOS tools via Homebrew Bundle (Brewfile = source of truth on macOS)
#------------------------------------------------------------------------------
ensure_brew_bundle() {
  [ "$OS_KIND" = macos ] || return 0
  if ! have brew; then
    warn "Homebrew not installed — install it first (https://brew.sh), then re-run:"
    warn '  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
    return
  fi
  log "brew bundle (Brewfile: CLI tools, casks, VS Code extensions, go/npm globals)"
  if brew bundle install --file="$DOTFILES_DIR/Brewfile" --no-upgrade; then
    ok "brew bundle"
  else
    warn "brew bundle had failures (continuing); re-run 'brew bundle --file=$DOTFILES_DIR/Brewfile' to retry"
  fi
}

#------------------------------------------------------------------------------
# 2b. Linux tools via pixi global (per-tool, individually idempotent)
#------------------------------------------------------------------------------
ensure_pixi_tools() {
  [ "$OS_KIND" = linux ] || { skip "pixi global tools (macOS uses Brewfile)"; return; }
  if ! have pixi; then warn "pixi not on PATH; skipping global tools"; return; fi
  local tools=(
    stow git curl wget jq bc tmux=3.4 nvim nodejs python=3.11
    ripgrep fd-find fzf zoxide bat eza lazygit gh tree htop
    ruff uv pre-commit stylua clang-format pandoc starship awscli
    terraform-ls
  )
  [ "$OS_KIND" = linux ] && tools+=(xclip sshfs)
  log "Installing pixi global tools (idempotent per tool)"
  for t in "${tools[@]}"; do
    pixi global install "$t" >/dev/null 2>&1 && ok "$t" || warn "pixi global install $t failed (continuing)"
  done
}

#------------------------------------------------------------------------------
# 2b'. stow fallback. conda-forge has no stow build for linux-aarch64 (Jetson
#      etc.), so `pixi global install stow` fails there. Without stow nothing
#      gets linked, so try harder: passwordless apt, then a user-local build
#      of GNU stow (pure Perl) into ~/.local. Never prompts for a password.
#------------------------------------------------------------------------------
STOW_VERSION="${STOW_VERSION:-2.4.1}"
ensure_stow() {
  export PATH="$HOME/.local/bin:$PATH"
  if have stow; then skip "stow available ($(command -v stow))"; return; fi

  if have apt-get && sudo -n true 2>/dev/null; then
    log "stow: installing via apt (passwordless sudo)"
    sudo -n apt-get install -y stow >/dev/null 2>&1 && have stow && { ok "stow (apt)"; return; }
    warn "apt-get install stow failed; trying a source build"
  fi

  if ! have perl || ! have make; then
    warn "stow: perl/make missing, cannot build from source"; return
  fi
  log "stow: building GNU stow $STOW_VERSION into ~/.local (no sudo)"
  local tmp; tmp="$(mktemp -d)"
  if fetch "https://ftp.gnu.org/gnu/stow/stow-${STOW_VERSION}.tar.gz" "$tmp/stow.tgz" \
     && tar xzf "$tmp/stow.tgz" -C "$tmp" \
     && (cd "$tmp/stow-${STOW_VERSION}" && ./configure --prefix="$HOME/.local" >/dev/null 2>&1 \
         && make install >/dev/null 2>&1) \
     && have stow; then
    ok "stow $STOW_VERSION built into ~/.local/bin"
  else
    warn "stow source build failed (install manually: sudo apt install stow)"
  fi
  rm -rf "$tmp"
}

#------------------------------------------------------------------------------
# 2c. Work around conda-forge nvim linking against a mangled soname
#     ("libunibilium.so.." — seen in nvim 0.11.7 / 0.12.5 linux-64 builds).
#     nvim's RPATH is $ORIGIN/../lib, so a symlink there satisfies the loader.
#     Re-run after every `pixi global update nvim` (the env is rebuilt).
#------------------------------------------------------------------------------
fix_nvim_unibilium() {
  [ "$OS_KIND" = linux ] || return 0
  local lib="$HOME/.pixi/envs/nvim/lib" bin="$HOME/.pixi/envs/nvim/bin/nvim"
  [ -x "$bin" ] || return 0
  if "$bin" --version >/dev/null 2>&1; then skip "nvim loads fine"; return; fi
  if "$bin" --version 2>&1 | grep -q 'libunibilium\.so\.\.' && [ -e "$lib/libunibilium.so.4" ]; then
    ln -sfn libunibilium.so.4 "$lib/libunibilium.so.." \
      && ok "nvim: symlinked libunibilium.so.. -> libunibilium.so.4 (conda-forge soname bug)" \
      || warn "nvim: could not create libunibilium.so.. symlink"
  else
    warn "nvim fails to start for a reason other than libunibilium; run 'nvim --version'"
  fi
}

#------------------------------------------------------------------------------
# 2d. Terraform via tfenv. homebrew-core dropped terraform and tflint after the
#     BUSL relicense, and the latest release may violate repo pins (e.g.
#     `~> 1.15.0`), so a version manager pins the default; a repo can override
#     it with a .terraform-version file.
#     macOS: tfenv from Brewfile (its wrapper keeps state in ~/.config/tfenv).
#     Linux: tfenv cloned to ~/.tfenv, linked into ~/.local/bin.
#     tflint: pixi global on both OSes (no longer in homebrew-core).
#------------------------------------------------------------------------------
TF_DEFAULT_VERSION="${TF_DEFAULT_VERSION:-1.15.6}"   # matches household-apps CI
ensure_terraform() {
  local tfenv="" b
  if [ "$OS_KIND" = linux ]; then
    if [ -d "$HOME/.tfenv" ]; then
      skip "tfenv already at ~/.tfenv"
    elif git clone --depth=1 https://github.com/tfutils/tfenv.git "$HOME/.tfenv" >/dev/null 2>&1; then
      ok "tfenv cloned to ~/.tfenv"
    else
      warn "git clone tfenv failed; skipping terraform"; return
    fi
    mkdir -p "$HOME/.local/bin"
    for b in tfenv terraform; do
      if [ -e "$HOME/.local/bin/$b" ] && [ ! -L "$HOME/.local/bin/$b" ]; then
        warn "~/.local/bin/$b is a real file; leaving it (remove it to use tfenv's $b)"
      else
        ln -sfn "$HOME/.tfenv/bin/$b" "$HOME/.local/bin/$b"
      fi
    done
    tfenv="$HOME/.tfenv/bin/tfenv"
  elif have tfenv; then
    tfenv="$(command -v tfenv)"
  elif have brew && [ -x "$(brew --prefix)/bin/tfenv" ]; then
    tfenv="$(brew --prefix)/bin/tfenv"
  else
    warn "tfenv not found (brew bundle failed?); skipping terraform"; return
  fi

  if "$tfenv" install "$TF_DEFAULT_VERSION" >/dev/null 2>&1; then
    ok "terraform $TF_DEFAULT_VERSION installed via tfenv"
  else
    warn "tfenv install $TF_DEFAULT_VERSION failed (continuing)"; return
  fi
  # Set the global default only once, so a later manual `tfenv use` sticks.
  if [ -f "$(cd "$HOME" && "$tfenv" version-file 2>/dev/null)" ]; then
    skip "tfenv default already set ($(cd "$HOME" && "$tfenv" version-name 2>/dev/null))"
  else
    "$tfenv" use "$TF_DEFAULT_VERSION" >/dev/null 2>&1 \
      && ok "tfenv default -> $TF_DEFAULT_VERSION" \
      || warn "tfenv use $TF_DEFAULT_VERSION failed"
  fi

  if have pixi; then
    pixi global install tflint >/dev/null 2>&1 && ok "tflint" || warn "pixi global install tflint failed (continuing)"
  else
    warn "pixi not on PATH; skipping tflint"
  fi
}

#------------------------------------------------------------------------------
# 3. Claude Code
#------------------------------------------------------------------------------
ensure_claude_code() {
  if have claude; then skip "claude code already installed"; return; fi
  log "Installing Claude Code"
  run_installer https://claude.ai/install.sh bash && ok "claude code installed" || warn "claude code install failed"
}

#------------------------------------------------------------------------------
# 3b. Codex CLI (OpenAI) — needed by bin/codex-fix, bin/codex-review
#     Official standalone installer: binary -> ~/.local/bin/codex, releases
#     under ~/.codex/packages/standalone. `codex login` afterwards is manual.
#------------------------------------------------------------------------------
ensure_codex() {
  # claude/codex installers both drop into ~/.local/bin; make sure we can see it
  export PATH="$HOME/.local/bin:$PATH"
  if have codex; then skip "codex already installed ($(codex --version 2>/dev/null))"; return; fi
  log "Installing Codex CLI"
  # CODEX_NON_INTERACTIVE=1: no "Start Codex now?" / uninstall-conflict prompts
  # (fine without a tty). ~/.local/bin being on PATH here makes the installer
  # skip its own rc-file edit — the stowed .bashrc/.zshrc already export it, and
  # after stow those rc files are symlinks into this repo.
  run_installer https://chatgpt.com/codex/install.sh env CODEX_NON_INTERACTIVE=1 sh \
    && ok "codex installed" || warn "codex install failed (re-run, or: curl -fsSL https://chatgpt.com/codex/install.sh | sh)"
}

#------------------------------------------------------------------------------
# 3c. Antigravity CLI (Google, `agy`) — Gemini from the terminal
#     macOS: Brewfile cask `antigravity-cli` (brew owns updates).
#     Linux: official installer, binary -> ~/.local/bin/agy (self-updates).
#     Sign-in (`agy`, then pick the Google Cloud project) is manual.
#------------------------------------------------------------------------------
ensure_antigravity_cli() {
  export PATH="$HOME/.local/bin:$PATH"
  if have agy; then skip "antigravity cli already installed ($(agy --version 2>/dev/null))"; return; fi
  if [ "$OS_KIND" != linux ]; then
    [ "$OS_KIND" = macos ] && warn "agy not found — it comes from the Brewfile cask (brew bundle)"
    return 0
  fi
  log "Installing Antigravity CLI (agy)"
  # The script ends with `agy install`, which sets up the shell profile. The
  # stowed rc files are symlinks into this repo, so check `git status` if it
  # appended a PATH line (~/.local/bin is already exported there).
  run_installer https://antigravity.google/cli/install.sh bash \
    && ok "antigravity cli installed" || warn "antigravity cli install failed (re-run, or: curl -fsSL https://antigravity.google/cli/install.sh | bash)"
}

#------------------------------------------------------------------------------
# 4. git submodules (no-op if none)
#------------------------------------------------------------------------------
ensure_submodules() {
  [ -d "$DOTFILES_DIR/.git" ] || { warn "$DOTFILES_DIR is not a git repo; skipping submodules"; return; }
  [ -f "$DOTFILES_DIR/.gitmodules" ] || { skip "no submodules"; return; }
  log "Updating git submodules"
  git -C "$DOTFILES_DIR" submodule update --init --recursive && ok "submodules up to date" || warn "submodule update failed"
}

#------------------------------------------------------------------------------
# 5. Pre-create dirs that must stay REAL (so stow folds at file-level)
#------------------------------------------------------------------------------
ensure_real_dirs() {
  for d in "$HOME/.config" "$HOME/.local" "$HOME/.local/bin" "$HOME/.local/share" "$HOME/.local/state" "$HOME/.claude"; do
    if [ -L "$d" ]; then
      warn "$d is a symlink (likely stow-folded); replace with a real dir before re-stowing"
    else
      mkdir -p "$d"
    fi
  done
}

#------------------------------------------------------------------------------
# 6. Backup conflicting real files/dirs (skip existing symlinks)
#------------------------------------------------------------------------------
backup_if_real() {
  local p="$1"
  [ -L "$p" ] && return 0
  # A real dir already holding symlinks into the repo is stow-managed
  # (--no-folding keeps dirs real); backing it up would just churn on re-runs.
  if [ -d "$p" ] && find "$p" -maxdepth 3 -type l -lname "*dotfiles*" 2>/dev/null | grep -q .; then
    return 0
  fi
  if [ -e "$p" ]; then
    mv "$p" "${p}.bak.${TS}" && ok "backup: $p -> ${p}.bak.${TS}" || warn "backup failed for $p"
  fi
}

backup_existing_targets() {
  log "Backing up pre-existing real files (symlinks left alone)"
  backup_if_real "$HOME/.tmux.conf"
  backup_if_real "$HOME/.config/kitty/kitty.conf"
  backup_if_real "$HOME/.config/starship.toml"
  backup_if_real "$HOME/.local/bin/tmux-dev"
  backup_if_real "$HOME/.local/bin/rdp-ssh"
  backup_if_real "$HOME/.config/nvim"
  backup_if_real "$HOME/.gitconfig"
  backup_if_real "$HOME/.config/git"
  for f in CLAUDE.md settings.json statusline.js; do backup_if_real "$HOME/.claude/$f"; done
  for d in agents commands skills hooks; do backup_if_real "$HOME/.claude/$d"; done
  if [ "$OS_KIND" = macos ]; then
    backup_if_real "$HOME/.zshrc"
    backup_if_real "$HOME/.aerospace.toml"
  elif [ "$OS_KIND" = linux ]; then
    backup_if_real "$HOME/.bashrc"
  fi
}

#------------------------------------------------------------------------------
# 7a. git identity lives in ~/.gitconfig.local (gitignored), never in the repo.
#     Only warn: committing with no identity fails loudly, a wrong one does not.
#------------------------------------------------------------------------------
ensure_gitconfig_local() {
  [ -f "$HOME/.gitconfig.local" ] && return 0
  warn "~/.gitconfig.local missing -> git has no user.name/email. Create it:"
  warn "  cp ~/.gitconfig.local.example ~/.gitconfig.local && \$EDITOR ~/.gitconfig.local"
}

#------------------------------------------------------------------------------
# 7b. Wire ~/.ssh/config to Include the managed config.d (idempotent, appends)
#------------------------------------------------------------------------------
ensure_ssh_include() {
  local cfg="$HOME/.ssh/config"
  mkdir -p "$HOME/.ssh/sockets"
  chmod 700 "$HOME/.ssh" "$HOME/.ssh/sockets" 2>/dev/null
  if [ -f "$cfg" ] && grep -q 'config\.d/\*\.conf' "$cfg" 2>/dev/null; then
    skip "~/.ssh/config already Includes config.d"
  else
    printf '\n# dotfiles: managed common settings (keep at END so per-host blocks above win)\nInclude ~/.ssh/config.d/*.conf\n' >> "$cfg"
    chmod 600 "$cfg" 2>/dev/null
    ok "added 'Include ~/.ssh/config.d/*.conf' to ~/.ssh/config"
  fi
}

#------------------------------------------------------------------------------
# 7. stow each package independently
#------------------------------------------------------------------------------
STOW_FAILED=0
run_stow() {
  if ! have stow; then
    err "stow not installed -> NO dotfiles were linked. Install it (sudo apt install stow) and re-run."
    STOW_FAILED=1; return
  fi
  log "Stowing $OS_KIND packages: ${STOW_PKGS[*]}"
  cd "$DOTFILES_DIR" || { err "cd $DOTFILES_DIR failed"; return; }
  for pkg in "${STOW_PKGS[@]}"; do
    [ -d "$pkg" ] || { warn "package '$pkg' not found; skipping"; continue; }
    if stow -R -t "$HOME" "$pkg" 2>/tmp/stow-${pkg}.err; then
      ok "stow $pkg"
    else
      warn "stow $pkg had conflicts; see /tmp/stow-${pkg}.err"
      STOW_FAILED=1
    fi
  done
}

run_unstow() {
  if ! have stow; then warn "stow not installed; nothing to remove"; return; fi
  log "Un-stowing $OS_KIND packages: ${STOW_PKGS[*]}"
  cd "$DOTFILES_DIR" || { err "cd $DOTFILES_DIR failed"; return; }
  for pkg in "${STOW_PKGS[@]}"; do
    [ -d "$pkg" ] || continue
    stow -D -t "$HOME" "$pkg" 2>/tmp/unstow-${pkg}.err && ok "unstow $pkg" || warn "unstow $pkg had issues; see /tmp/unstow-${pkg}.err"
  done
}

#------------------------------------------------------------------------------
# 8. tpm
#------------------------------------------------------------------------------
ensure_tpm() {
  if [ -d "$HOME/.tmux/plugins/tpm" ]; then skip "tpm already installed"; return; fi
  log "Installing tmux plugin manager (tpm)"
  git clone https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm" >/dev/null 2>&1 && ok "tpm installed" || warn "tpm clone failed"
}

#------------------------------------------------------------------------------
# 9. ~/work -> $WORK_DIR (shared NAS, external drive, ...). Mechanism only:
#    the path is machine-local, so export WORK_DIR from ~/.bashrc.local /
#    ~/.zshrc.local (or pass it: WORK_DIR=/path ./install.sh). Unset → skipped.
#------------------------------------------------------------------------------
ensure_work_dir() {
  local target="${WORK_DIR:-}" link="${WORK_LINK:-$HOME/work}"
  if [ -z "$target" ]; then skip "WORK_DIR not set; skipping $link symlink"; return; fi
  if [ ! -d "$target" ]; then warn "WORK_DIR=$target is not a directory (not mounted?); skipping $link"; return; fi
  if [ -L "$link" ]; then
    if [ "$(readlink "$link")" = "$target" ]; then
      skip "$link already -> $target"
    else
      ln -sfn "$target" "$link" && ok "$link -> $target (updated)" || warn "failed to update $link"
    fi
  elif [ -e "$link" ]; then
    warn "$link exists and is not a symlink; leaving it alone (move it aside to link $target)"
  else
    ln -s "$target" "$link" && ok "$link -> $target" || warn "failed to create $link"
  fi
}

#------------------------------------------------------------------------------
# main
#------------------------------------------------------------------------------
main() {
  local action=install
  case "${1:-}" in
    ""|install)     ;;
    --uninstall|-u) action=uninstall ;;
    *) err "unknown arg: $1 (use --uninstall to remove symlinks)"; exit 2 ;;
  esac

  log "Dotfiles installer (idempotent) — DOTFILES_DIR=$DOTFILES_DIR, OS=$OS_KIND"
  [ -d "$DOTFILES_DIR" ] || { err "$DOTFILES_DIR not found. Clone your dotfiles there first."; exit 1; }

  if [ "$action" = uninstall ]; then run_unstow; log "Done."; return 0; fi

  ensure_pixi
  ensure_brew_bundle
  ensure_pixi_tools
  ensure_stow
  fix_nvim_unibilium
  ensure_terraform
  ensure_claude_code
  ensure_codex
  ensure_antigravity_cli
  ensure_submodules
  ensure_real_dirs
  backup_existing_targets
  run_stow
  ensure_gitconfig_local
  ensure_ssh_include
  ensure_tpm
  ensure_work_dir

  log "Done."
  cat <<'EOF'
  Next steps:
    - Open a new shell (or 'source ~/.zshrc') to pick up PATH changes
    - Put machine-local config (anyenv, ANTHROPIC_API_KEY, host paths) in ~/.zshrc.local
    - Shared work dir: export WORK_DIR=/path/to/nas in ~/.bashrc.local / ~/.zshrc.local
      and re-run ./install.sh to get ~/work -> $WORK_DIR (skipped when unset)
    - In tmux, press prefix+I (Ctrl-a I) to install tpm plugins
    - 'codex login' once (needed by codex-fix / codex-review, the cross-model fallback)
    - 'agy' once to sign in (Antigravity CLI / Gemini; pick your Google Cloud project)
    - ~/.ssh/config now Includes config.d/*.conf (ControlMaster + ban-safe keepalive)
    - git identity is NOT in the repo: cp ~/.gitconfig.local.example ~/.gitconfig.local
      and edit (name/email + per-remote ssh key routing; see README "Git identities")
    - macOS: CLI tools, casks (incl. fuse-t for vdd sshfs), VS Code extensions,
      go/npm globals all come from ./Brewfile — see docs/macos-extras.md for notes
EOF
  if [ "$STOW_FAILED" -ne 0 ]; then
    err "Linking was INCOMPLETE (stow missing or conflicts) — see messages above."
    return 1
  fi
}

main "$@"
