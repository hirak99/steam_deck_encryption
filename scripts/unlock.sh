#!/bin/bash
# Single-file Steam Deck LUKS home unlocker.
# Add this script to Steam as a Non-Steam game shortcut.
#
# Phases:
#   (no args) : Launch an interactive xterm running `sudo <this script> --unlock`.
#   --unlock  : Interactive phase — encrypt swap, unlock /home/container, and
#               hand off to `--mount` via `systemd-run` (outside Steam's cgroup).
#   --mount   : Non-interactive phase — pause SDDM, wait for unencrypted Steam
#               to exit, mount /dev/mapper/deck_alt onto /home/deck, run hooks,
#               bind original /home, and resume SDDM.
#
# Set DEBUG=1 for bash trace output (`set -x`).

set -euo pipefail
[[ "${DEBUG:-0}" == "1" ]] && set -x

PHASE="init"
SDDM_PID=""

log() {
  echo "[unlock:${PHASE} $(date +%H:%M:%S)] $*"
}

phase_launch() {
  local self
  self=$(realpath "$0")
  exec xterm -e sudo "$self" --unlock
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

  # Encrypt swap.
  # Note: After this is run once, swap will not mount for the unencrypted partition.
  # To revert, simply execute `mkswap /home/swapfile`.
  if [[ ! -e /dev/mapper/swap ]]; then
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

  log "Starting non-interactive mount phase (logs: journalctl -u steam-deck-unlock)..."
  systemd-run --unit=steam-deck-unlock /usr/bin/bash "$self" --mount
}

phase_mount() {
  cleanup() {
    local exit_code=$?
    if [[ -n "$SDDM_PID" ]]; then
      log "Resuming SDDM (PID ${SDDM_PID})..."
      kill -CONT "$SDDM_PID" || true
    fi
    if [[ "$exit_code" -ne 0 ]]; then
      log "ERROR: Mount phase exited with code ${exit_code}."
    fi
  }
  trap cleanup EXIT

  # Shut down unencrypted Steam BEFORE mounting /home/deck so Steam does not
  # flush its shutdown state (e.g. config.vdf) onto the encrypted container.
  SDDM_PID=$(pgrep -o sddm)
  log "Pausing SDDM (PID ${SDDM_PID})..."
  kill -STOP "$SDDM_PID"
  log "Stopping Steam and waiting for it to exit..."
  killall steam || true
  pidwait steam || true
  log "Steam stopped."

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
${optional_startup_user}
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
  case "${1:-}" in
    "")
      PHASE="launch"
      phase_launch
      ;;
    --unlock)
      PHASE="unlock"
      phase_unlock
      ;;
    --mount)
      PHASE="mount"
      phase_mount
      ;;
    *)
      echo "Usage: $0 [--unlock|--mount]" >&2
      exit 1
      ;;
  esac
}

main "$@"
