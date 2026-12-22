#!/bin/bash
# Install or update stabledrop-deploy for one lane on this box. Run as root from a
# checkout of this repo; safe to run again (it replaces, never appends twice).
#
#   sudo box/install.sh <lane> <public-key-file>   first install, or to rotate the lane's key
#   sudo box/install.sh <lane>                     refresh the script and confs, keep the key
#
# e.g. sudo box/install.sh test /tmp/deploy_test.pub
#
# It does NOT touch gituser or the docker group: the old deploy path keeps working
# until the workflows have moved over and you remove it yourself (see INSTALL.md).

set -euo pipefail
umask 022

LANE=${1:?usage: install.sh <lane> [public-key-file]}
PUBKEY_FILE=${2:-}
HERE=$(cd "$(dirname "$0")" && pwd)

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
[[ $LANE =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || { echo "bad lane" >&2; exit 1; }
[ -d "$HERE/lanes/$LANE" ] || { echo "no lanes/$LANE in this checkout" >&2; exit 1; }
ak=/home/deploy/.ssh/authorized_keys
if [ -n "$PUBKEY_FILE" ]; then
  PUBKEY=$(head -n1 "$PUBKEY_FILE")
  [[ $PUBKEY =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+ ]] || { echo "expected an ssh-ed25519 public key" >&2; exit 1; }
  PUBKEY=$(awk '{print $1" "$2}' <<< "$PUBKEY")
elif ! grep -q " stabledrop-deploy-$LANE\$" "$ak" 2>/dev/null; then
  echo "lane '$LANE' has no key on this box yet: pass its public key file" >&2; exit 1
fi

command -v jq >/dev/null || apt-get install -y jq
command -v flock >/dev/null || apt-get install -y util-linux

install -o root -g root -m 0755 "$HERE/stabledrop-deploy" /usr/local/sbin/stabledrop-deploy

# This lane's services, exactly as in the repo: confs removed from the repo are removed here.
install -d -o root -g root -m 0755 /etc/stabledrop-deploy
rm -rf "/etc/stabledrop-deploy/$LANE.new"
install -d -o root -g root -m 0755 "/etc/stabledrop-deploy/$LANE.new"
install -o root -g root -m 0644 "$HERE/lanes/$LANE/"*.conf "/etc/stabledrop-deploy/$LANE.new/"
rm -rf "/etc/stabledrop-deploy/$LANE"
mv "/etc/stabledrop-deploy/$LANE.new" "/etc/stabledrop-deploy/$LANE"
install -d -o root -g root -m 0700 /var/lib/stabledrop-deploy /var/lib/stabledrop-deploy/incoming

# The docker networks this lane's confs name (NETWORK and EXTRA_NETWORKS), created if missing.
# Each lane has its own (test: testnet, cherry: webnet) so the two cannot reach each other; an
# existing network is never changed. Docker's built-in networks are not ours to create.
for conf in "/etc/stabledrop-deploy/$LANE/"*.conf; do
  # A subshell, so one conf's settings never leak into the next or into this script.
  # shellcheck disable=SC1090
  (NETWORK='' EXTRA_NETWORKS=(); . "$conf"; printf '%s\n' "$NETWORK" "${EXTRA_NETWORKS[@]}")
done | sort -u | while read -r net; do
  case $net in ''|bridge|host|none) continue ;; esac
  if ! docker network inspect "$net" >/dev/null 2>&1; then
    docker network create "$net" >/dev/null
    echo "Created docker network '$net'."
  fi
done

# A user that can do nothing but this: locked password, not in the docker group.
if ! id deploy >/dev/null 2>&1; then
  useradd --system --create-home --shell /bin/sh deploy
fi
if id -nG deploy | tr ' ' '\n' | grep -qx docker; then gpasswd -d deploy docker; fi

# sudo may run the script with exactly one argument per installed lane, nothing else.
lanes=$(find /etc/stabledrop-deploy -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
sudoers=$(mktemp)
{
  echo '# Managed by stabledrop deploy box/install.sh'
  echo 'Defaults!/usr/local/sbin/stabledrop-deploy env_keep += "SSH_ORIGINAL_COMMAND SSH_CLIENT"'
  for l in $lanes; do echo "deploy ALL=(root) NOPASSWD: /usr/local/sbin/stabledrop-deploy $l"; done
} > "$sudoers"
visudo -cf "$sudoers" >/dev/null
install -o root -g root -m 0440 "$sudoers" /etc/sudoers.d/stabledrop-deploy
rm -f "$sudoers"

# authorized_keys is root-owned so the deploy user cannot rewrite its own restrictions.
# One line per lane, tagged with the lane so a re-run replaces it (this is the rotation path).
if [ -n "$PUBKEY_FILE" ]; then
  install -d -o root -g deploy -m 0750 "$(dirname "$ak")"
  touch "$ak"
  grep -v " stabledrop-deploy-$LANE\$" "$ak" > "$ak.new" || true
  echo "restrict,command=\"/usr/bin/sudo -n /usr/local/sbin/stabledrop-deploy $LANE\" $PUBKEY stabledrop-deploy-$LANE" >> "$ak.new"
  install -o root -g deploy -m 0640 "$ak.new" "$ak"
  rm -f "$ak.new"
else
  echo "Kept lane '$LANE''s existing key."
fi

if grep -qiE '^\s*AllowUsers' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
   && ! grep -qiE '^\s*AllowUsers.*\bdeploy\b' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null; then
  echo "WARNING: sshd has an AllowUsers list without 'deploy'; add it and reload sshd." >&2
fi

echo "Installed lane '$LANE' with services:"
ls "/etc/stabledrop-deploy/$LANE"
echo
echo "This box's host key, for the environment's DEPLOY_HOST_KEY variable:"
awk '{print $1" "$2}' /etc/ssh/ssh_host_ed25519_key.pub
