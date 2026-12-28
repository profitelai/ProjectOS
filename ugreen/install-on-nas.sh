#!/bin/sh
# Install ProjectOS with Claude on your own NAS, for your own use.
# Run it on the NAS, in the folder that holds Dockerfile, server/ and web/:
#
#     sudo sh install-on-nas.sh
#
# Claude runs on your own plan through the official Claude CLI, the way
# github.com/profitelai/claude-cli-setup does it: get a token on your computer with
# `claude setup-token` and paste it when asked. No API key is used. Run the script again to change anything.
set -eu
cd "$(dirname "$0")"

PORT=8765
VOLUME=${PROJECTOS_VOLUME:-/volume1}

stop() { echo "$1" >&2; exit 1; }

# Reads one line without showing it
secret() {
    printf '%s' "$1" >&2
    stty -echo 2>/dev/null || true
    IFS= read -r REPLY || REPLY=""
    stty echo 2>/dev/null || true
    echo >&2
}

[ "$(id -u)" = 0 ] || stop "Docker needs administrator rights here. Run:  sudo sh $0"
command -v docker >/dev/null 2>&1 || stop "Docker is not installed. Install it from the NAS App Center first."

echo "Folders on $VOLUME:"
for folder in "$VOLUME"/*/; do
    name=${folder%/}; name=${name##*/}
    case $name in "@"*) ;; *) echo "  $name" ;; esac
done
echo "Type the folders ProjectOS may see and change, one per line. Press Enter on an empty line when done."
mounts=""
while IFS= read -r name && [ -n "$name" ]; do
    case $name in */*|*:*|*'"'*|*'$'*|*\\*|.|..) stop "That folder name cannot be used: $name" ;; esac
    [ -d "$VOLUME/$name" ] || stop "There is no folder \"$name\" on $VOLUME."
    mounts="$mounts      - \"$VOLUME/$name:/shares/$name\"
"
done
[ -n "$mounts" ] || stop "No folders were chosen."

secret "Choose a password for ProjectOS (8 characters or more): "
password=$REPLY
[ "${#password}" -ge 8 ] || stop "The password needs at least 8 characters."
secret "Paste your Claude token from 'claude setup-token' (or press Enter to skip): "
token=$REPLY
case "$password$token" in *"'"*) stop "The password and token cannot contain a ' character." ;; esac

umask 077
{
    printf "PROJECTOS_PASSWORD='%s'\n" "$password"
    if [ -n "$token" ]; then printf "CLAUDE_CODE_OAUTH_TOKEN='%s'\n" "$token"; fi
} > .env
chmod 600 .env

cat > docker-compose.yaml <<EOF
services:
  projectos:
    image: projectos-nas:private
    container_name: projectos-nas
    restart: unless-stopped
    user: "${SUDO_UID:-1000}:${SUDO_GID:-10}"
    ports:
      - "$PORT:8765"
    env_file: .env
    read_only: true
    tmpfs:
      - /tmp
    security_opt:
      - no-new-privileges:true
    volumes:
$mounts
EOF

echo "Building. This downloads Python and the Claude CLI (about 200 MB) and takes a few minutes."
docker build --build-arg WITH_CLAUDE=1 -t projectos-nas:private .
docker compose up -d

if [ -z "$token" ]; then
    echo "Claude is not signed in: run this script again with a token to use it."
elif docker compose exec -T -e HOME=/tmp projectos claude -p --model haiku --tools "" "Reply with exactly: OK" </dev/null; then
    echo "Claude answered: it is signed in on your plan."
else
    echo "Claude did not answer. The token may be wrong or expired: run claude setup-token and this script again."
fi

echo
echo "ProjectOS is running. Open  http://<your NAS address>:$PORT  on your home network."
echo "Do not forward this port to the internet."
