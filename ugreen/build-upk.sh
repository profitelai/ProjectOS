#!/bin/bash
# Builds the UGREEN package. Needs Docker, and UGREEN's Linux packer (ugcli-linux-amd64)
# from https://developer.ugnas.com . The package has to be made on Linux, so ugcli
# runs inside a Debian 12 container.
#   ./build-upk.sh /path/to/ugcli-linux-amd64 [build number]
set -euo pipefail
cd "$(dirname "$0")"

UGCLI="${1:?Give the path to ugcli-linux-amd64}"
BUILD="${2:-1}"
VERSION="$(awk '$1 == "version:" {print $2}' app/project.yaml)"
IMAGE="profitelai/projectos:$VERSION"   # the name docker save records

[ -x "$UGCLI" ] || { echo "Run first: chmod +x $UGCLI" >&2; exit 1; }
mkdir -p app/rootfs_amd64/images
rm -f app/rootfs_amd64/images/projectos-*.tar   # the packer refuses an image from an earlier version
docker build --platform linux/amd64 --provenance=false -t "$IMAGE" .
docker save -o "app/rootfs_amd64/images/projectos-$VERSION.tar" "$IMAGE"
# The packer gets no network and sees only the package folder
docker run --rm --platform linux/amd64 --network none \
    -v "$PWD/app:/project" -v "$(cd "$(dirname "$UGCLI")" && pwd)/$(basename "$UGCLI"):/usr/local/bin/ugcli:ro" \
    -w /project debian:12-slim ugcli pack --build "$BUILD" --arch amd64
echo "Package:"
ls app/build_dir/pkgs/upk/*.upk
