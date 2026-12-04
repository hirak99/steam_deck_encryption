#!/bin/bash
# Single-file Steam Deck LUKS home unlocker.
# Add this script to Steam as a Non-Steam game shortcut.
#
# Phases:
#   (no args) : Launch an interactive xterm running `sudo <this script> --unlock`.
#   --unlock  : Interactive phase — encrypt swap (unless --no-swap / ENCRYPT_SWAP=0),
#               unlock /home/container, and hand off to `--mount` via `systemd-run`
#               (outside Steam's cgroup).
#   --mount   : Non-interactive phase — stop SDDM (cleanly stopping gamescope
#               and unencrypted Steam), mount /dev/mapper/deck_alt onto
#               /home/deck, run hooks, bind original /home, and start SDDM.
#
# Options:
#   --no-swap / ENCRYPT_SWAP=0 : Skip encrypted swap setup (default: enabled).
#   --debug   / DEBUG=1        : Enable bash trace output (`set -x`).

set -euo pipefail

PHASE="init"
ENCRYPT_SWAP="${ENCRYPT_SWAP:-1}"
DEBUG="${DEBUG:-0}"

log() {
  echo "[unlock:${PHASE} $(date +%H:%M:%S)] $*"
}

phase_launch() {
  local self
  self=$(realpath "$0")
  local -a args=(--unlock)
  [[ "$ENCRYPT_SWAP" == "0" ]] && args+=(--no-swap)
  [[ "$DEBUG" == "1" ]] && args+=(--debug)
  exec xterm -e sudo "$self" "${args[@]}"
}

phase_unlock() {
  local self
  self=$(realpath "$0")

  on_error() {
    local exit_code=$?
    echo
    log "ERROR: Unlock failed on line ${BASH_LINENO[0]} (exit code ${exit_code})."
    read -r -p "Press Enter to close..."
    exit "${exit_code}"
  }
  trap on_error ERR

  # Encrypt swap (unless disabled with --no-swap or ENCRYPT_SWAP=0).
  # Note: After this is run once, swap will not mount for the unencrypted partition.
  # To revert, simply execute `mkswap /home/swapfile`.
  if [[ "$ENCRYPT_SWAP" == "0" ]]; then
    log "Encrypted swap disabled (--no-swap / ENCRYPT_SWAP=0), skipping."
  elif [[ ! -e /dev/mapper/swap ]]; then
    log "Setting up encrypted swap..."
    swapoff -a
    cryptsetup open /home/swapfile swap --type=plain --cipher=aes-xts-plain64 --key-file=/dev/urandom
    mkswap /dev/mapper/swap
    swapon /dev/mapper/swap
    log "Encrypted swap enabled."
  else
    log "Encrypted swap already active, skipping."
  fi

  # Unlock home. This will ask for the decryption password.
  if [[ ! -e /dev/mapper/deck_alt ]]; then
    log "Unlocking encrypted container /home/container..."
    cryptsetup open /home/container deck_alt - --allow-discards
    log "Container unlocked at /dev/mapper/deck_alt."
  else
    log "/dev/mapper/deck_alt is already unlocked."
  fi

  local -a mount_args=(--mount)
  [[ "$DEBUG" == "1" ]] && mount_args+=(--debug)

  log "Starting non-interactive mount phase (logs: journalctl -u steam-deck-unlock)..."
  systemd-run --unit=steam-deck-unlock /usr/bin/bash "$self" "${mount_args[@]}"
}

phase_mount() {
  cleanup() {
    local exit_code=$?
    log "Starting SDDM..."
    systemctl start sddm || true
    if [[ "$exit_code" -ne 0 ]]; then
      log "ERROR: Mount phase exited with code ${exit_code}."
    fi
  }
  trap cleanup EXIT

  # Stop SDDM cleanly BEFORE mounting /home/deck.
  # Stopping SDDM shuts down gamescope-session and Steam without respawning them,
  # ensuring the unencrypted Steam cannot flush config.vdf onto the encrypted container.
  log "Stopping SDDM and unencrypted Steam session..."
  systemctl stop sddm

  # Wait briefly in case any Steam process is still flushing to disk.
  if pgrep -x steam >/dev/null 2>&1; then
    log "Waiting for remaining Steam processes to exit..."
    timeout 15 pidwait -x steam || true
  fi
  log "Steam session stopped."

  # Point /home/deck to the unlocked container.
  log "Mounting /dev/mapper/deck_alt onto /home/deck..."
  mount /dev/mapper/deck_alt /home/deck

  # Run optional root autostart script if present.
  # This can be used for example to automatically unlock and mount sdcard with a keyfile.
  local optional_startup_root=/home/deck/on_decrypt_root.sh
  if [[ -f "$optional_startup_root" ]]; then
    # For safety, ensure that user programs cannot write to this script.
    if [[ "$(stat -L -c "%a %G %U" "$optional_startup_root")" != "744 root root" ]]; then
      log "WARNING: $optional_startup_root exists but is not owned by root:root with mode 744. Skipping."
      sleep 5
    else
      log "Running $optional_startup_root..."
      "$optional_startup_root" || log "WARNING: $optional_startup_root exited with non-zero status."
    fi
  fi

  # Run optional user ~/on_decrypt_user.sh if present in the unlocked home.
  # This can be used to start your own services or carry out any maintenance on unlock.
  local optional_startup_user=/home/deck/on_decrypt_user.sh
  if [[ -f "$optional_startup_user" ]]; then
    log "Running $optional_startup_user as deck..."
    # Need to set a few variables, otherwise systemctl --user does not work.
    # See https://askubuntu.com/questions/1007055/systemctl-edit-problem-failed-to-connect-to-bus
    local user_xdg_dir=/run/user/1000
    sudo su - deck <<EOF || log "WARNING: $optional_startup_user exited with non-zero status."
export XDG_RUNTIME_DIR=${user_xdg_dir}
export DBUS_SESSION_BUS_ADDRESS="unix:path=${user_xdg_dir}/bus"
"${optional_startup_user}"
EOF
  fi

  # For convenience, keep the unencrypted home mounted in some location to maintain access to it.
  local original_home=/run/mount/_home_dirs_orig
  # See https://unix.stackexchange.com/questions/4426/access-to-original-contents-of-mount-point
  # Note: This must be done _after_ we mount the replacement and not before.
  log "Binding original unencrypted /home to $original_home..."
  mkdir -p "$original_home"
  mount --bind /home "$original_home"
  ln -sfn "$original_home/deck" "$(dirname "$original_home")/_deck_orig"

  # Allow SDDM to continue and restart Steam (handled by EXIT trap).
  log "Unlock complete."
}

# Wrap execution in main() so bash parses the entire script into memory before
# /home/deck is mounted over this file's path.
main() {
  local mode="launch"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --unlock)
        mode="unlock"
        ;;
      --mount)
        mode="mount"
        ;;
      --no-swap)
        ENCRYPT_SWAP="0"
        ;;
      --debug)
        DEBUG="1"
        ;;
      -h|--help)
        echo "Usage: $0 [--unlock|--mount] [--no-swap] [--debug]"
        exit 0
        ;;
      *)
        echo "Usage: $0 [--unlock|--mount] [--no-swap] [--debug]" >&2
        exit 1
        ;;
    esac
    shift
  done

  [[ "$DEBUG" == "1" ]] && set -x

  PHASE="$mode"
  case "$mode" in
    launch)
      phase_launch
      ;;
    unlock)
      phase_unlock
      ;;
    mount)
      phase_mount
      ;;
  esac
}

main "$@"
