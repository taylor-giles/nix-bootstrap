#!/usr/bin/env bash
# Fresh-install bootstrap for NixOS. See README.md for usage and prerequisites.
#
# Usage: ./bootstrap.sh <hostname>

set -euo pipefail

# Preflight checks — fail fast before touching anything
if [ "$(id -u)" -ne 0 ]; then
  echo "error: must be run as root" >&2
  exit 1
fi

if ! mountpoint -q /mnt; then
  echo "error: /mnt is not mounted — partition and mount the target disk first" >&2
  exit 1
fi

if ! mountpoint -q /mnt/boot; then
  echo "error: /mnt/boot is not mounted — mount the boot partition first" >&2
  exit 1
fi

# Refuses to run if machine is already bootstrapped
if [ -e /etc/age/host.key ]; then
  echo "error: /etc/age/host.key already exists on this machine." >&2
  echo "This host has already been bootstrapped - re-running bootstrap.sh is not supported." >&2
  echo "To regenerate hardware-configuration.nix or a missing agenix key, use 'nixman regen-host' instead." >&2
  exit 1
fi

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 <hostname>" >&2
  exit 1
fi

HOSTNAME="$1"
REPO_URL=""
HOST_FILE_REL="hosts/$HOSTNAME/default.nix"

export NIX_CONFIG="experimental-features = nix-command flakes"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

read -rp "Repo URL: " REPO_URL

# Only authenticate if the repo isn't already reachable. gh is used (device
# flow: no browser needed here) only for github.com URLs.
USED_GH=0
repo_reachable() {
  GIT_TERMINAL_PROMPT=0 git ls-remote "$REPO_URL" HEAD >/dev/null 2>&1
}

if ! repo_reachable; then
  case "$REPO_URL" in
    https://github.com/*|http://github.com/*)
      echo "$REPO_URL is not accessible without authentication; logging in with gh."
      echo "gh will print a code - enter it at https://github.com/login/device on any other device."
      nix shell nixpkgs#gh --command gh auth login -h github.com -p https -w
      nix shell nixpkgs#gh --command gh auth setup-git -h github.com
      USED_GH=1
      ;;
  esac
  if ! repo_reachable; then
    echo "error: cannot access $REPO_URL (configure git credentials for it and re-run)" >&2
    exit 1
  fi
fi

# Clone to a temp dir first so we can read NIX_CONFIG_DIR from the host config
git clone "$REPO_URL" "$TMPDIR/repo"

if [ ! -d "$TMPDIR/repo/hosts/$HOSTNAME" ]; then
  echo "error: hosts/$HOSTNAME does not exist in $REPO_URL" >&2
  echo "Create and push that host's configuration first, then re-run this script." >&2
  exit 1
fi

# Read install directory from the host config
DIRECTORY="$(grep -oP 'NIX_CONFIG_DIR\s*=\s*"\K[^"]+' "$TMPDIR/repo/$HOST_FILE_REL" || true)"

if [ -z "$DIRECTORY" ]; then
  echo "error: NIX_CONFIG_DIR is not set in $HOST_FILE_REL" >&2
  echo "Add 'environment.variables.NIX_CONFIG_DIR = \"/path/to/nix-config\";' to that file and push." >&2
  exit 1
fi

case "$DIRECTORY" in
  /*) ;;
  *)
    echo "error: NIX_CONFIG_DIR in $HOST_FILE_REL must be an absolute path" >&2
    exit 1
    ;;
esac

TARGET_DIR="/mnt$DIRECTORY"

# Overwrite any existing clone at the target location
if [ -e "$TARGET_DIR" ]; then
  rm -rf "$TARGET_DIR"
fi

mkdir -p "$(dirname "$TARGET_DIR")"
mv "$TMPDIR/repo" "$TARGET_DIR"

# Identity for commits made by this script
BOOTSTRAP_GIT=(git -C "$TARGET_DIR" -c user.name="NixOS Bootstrap" -c user.email="")

# All auto-commits go on a dedicated branch so master isn't pushed directly
BOOTSTRAP_BRANCH="$HOSTNAME-bootstrap"
git -C "$TARGET_DIR" checkout -b "$BOOTSTRAP_BRANCH"

# Generate this host's hardware-configuration.nix and commit it
nixos-generate-config --root /mnt --show-hardware-config \
  > "$TARGET_DIR/hosts/$HOSTNAME/hardware-configuration.nix"

git -C "$TARGET_DIR" add "hosts/$HOSTNAME/hardware-configuration.nix"
"${BOOTSTRAP_GIT[@]}" commit -m "Add hardware-configuration.nix for $HOSTNAME"

# Check early for duplicate host key
HOST_KEY_FILE="$TARGET_DIR/hosts/$HOSTNAME/age-key.pub"
if [ -e "$HOST_KEY_FILE" ]; then
  echo "error: $HOST_KEY_FILE already exists - $HOSTNAME has already been bootstrapped." >&2
  echo "To regenerate hardware-configuration.nix or a missing agenix key on that host, use 'nixman regen-host' instead." >&2
  exit 1
fi

# Do the install
nixos-install --root /mnt --no-root-passwd --flake "$TARGET_DIR#$HOSTNAME"

# Set passwords for root and normal users not already configured declaratively.
# Ask Nix directly which users have isNormalUser = true — no passwd parsing needed.
normal_users="$(nix eval --raw \
  "$TARGET_DIR#nixosConfigurations.$HOSTNAME.config.users.users" \
  --apply 'users: builtins.concatStringsSep "\n"
    (builtins.filter (n: users.${n}.isNormalUser or false)
      (builtins.attrNames users))')" \
  || { echo "error: nix eval failed (exit $?) — cannot determine user list" >&2; exit 1; }
mapfile -t _users <<< $'root\n'"$normal_users"
for username in "${_users[@]}"; do
  [ -z "$username" ] && continue
  USER_HASH="$(grep "^$username:" /mnt/etc/shadow 2>/dev/null | cut -d: -f2 || true)"
  # Real crypt hashes start with '$'; anything else means no password set
  case "$USER_HASH" in '$'*) continue ;; esac

  while true; do
    read -rsp "Password for $username (Enter to leave locked): " USER_PASS
    echo
    if [ -z "$USER_PASS" ]; then
      echo "$username will remain locked."
      break
    fi
    read -rsp "Confirm password for $username: " USER_PASS2
    echo
    if [ "$USER_PASS" = "$USER_PASS2" ]; then
      printf '%s:%s\n' "$username" "$USER_PASS" | chpasswd --root /mnt
      echo "Password set for $username."
      break
    fi
    echo "Passwords do not match, try again."
  done
done

# Generate new age keypair
install -d -m 700 /mnt/etc/age
rm -f /mnt/etc/age/host.key
nix shell nixpkgs#age --command age-keygen -o /mnt/etc/age/host.key
chmod 600 /mnt/etc/age/host.key
AGE_PUBKEY="$(nix shell nixpkgs#age --command age-keygen -y /mnt/etc/age/host.key)"

# Persist new agenix key
printf '%s\n' "$AGE_PUBKEY" > "$HOST_KEY_FILE"
git -C "$TARGET_DIR" add "hosts/$HOSTNAME/age-key.pub"
"${BOOTSTRAP_GIT[@]}" commit -m "Add agenix key for $HOSTNAME"
git -C "$TARGET_DIR" push origin "$BOOTSTRAP_BRANCH"
git -C "$TARGET_DIR" checkout master

# Carry the gh login over to the installed system so git keeps working there.
# Only done when the config lives under /mnt/home/<user>; that user gets it.
# system-profiles/core installs gh and its git credential helper.
GH_DEST=""
GH_COPIED=0
if [ "$USED_GH" -eq 1 ] && [ -f "$HOME/.config/gh/hosts.yml" ]; then
  case "$TARGET_DIR" in
    /mnt/home/*/*) GH_DEST="/mnt/home/$(echo "${TARGET_DIR#/mnt/home/}" | cut -d/ -f1)" ;;
  esac
  if [ -n "$GH_DEST" ] && [ -d "$GH_DEST" ]; then
    install -d -m 700 "$GH_DEST/.config/gh"
    install -m 600 "$HOME/.config/gh/hosts.yml" "$GH_DEST/.config/gh/hosts.yml"
    chown --reference="$GH_DEST" "$GH_DEST/.config" "$GH_DEST/.config/gh" "$GH_DEST/.config/gh/hosts.yml"
    GH_COPIED=1
  fi
fi

# The clone was made as root - match parent dir owner
chown -R --reference="$(dirname "$TARGET_DIR")" "$TARGET_DIR"

echo
echo "Bootstrap complete! Next steps:"
echo "  > Merge branch '$BOOTSTRAP_BRANCH' into master on your git remote"
echo "  > Run 'nixman reencrypt' on an existing host, then push the new secrets"
echo "  > Reboot (out of live boot) on this machine and log in"
echo "  > Run 'nixman update' on this machine"
if [ "$GH_COPIED" -eq 1 ]; then
  echo "  > Your gh login was copied to ${GH_DEST#/mnt}/.config/gh/hosts.yml; it will be used once the config's gh profile is applied"
elif [ "$USED_GH" -eq 1 ]; then
  echo "  > gh credentials were not copied to the new system; run 'gh auth login' after first boot"
fi
