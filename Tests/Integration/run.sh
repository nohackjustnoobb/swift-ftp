#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
trust_dir=$(mktemp -d)

compose() {
    docker compose -f Tests/Integration/compose.yaml -p "swiftftp-test-$$" "$@"
}

cleanup() {
    compose down || true
    rm -rf "$trust_dir"
}
trap cleanup EXIT

BUILDX_CONFIG="${BUILDX_CONFIG:-$trust_dir/buildx}" compose build ftp
if ! compose up --no-build --wait; then
    compose logs
    exit 1
fi
compose cp implicit:/tmp/server.pem "$trust_dir/implicit.pem"
compose cp explicit:/tmp/server.pem "$trust_dir/explicit.pem"
host_key=$(compose exec -T sftp cat /etc/ssh/ssh_host_ed25519_key.pub)
printf '[127.0.0.1]:2222 %s\n' "$host_key" > "$trust_dir/known_hosts"
touch "$trust_dir/empty_known_hosts"

SWIFTFTP_INTEGRATION_DIR="$trust_dir" swift test "$@"
