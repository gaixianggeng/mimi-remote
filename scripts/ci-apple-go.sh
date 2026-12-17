#!/usr/bin/env bash
# Runs from the reviewed Studio checkout. Stream the tree, never the host home,
# Git history, signing environment or a writable mount, to the dedicated VM.
set -euo pipefail
tree="$(git rev-parse --verify 'HEAD^{tree}')"
[[ "$tree" =~ ^[0-9a-f]{40}$ ]]
case "$(limactl list mimi-go --format '{{.Status}}')" in
  Running) ;;
  Stopped) limactl start --tty=false mimi-go >/dev/null ;;
  *) echo "Studio Linux VM unavailable" >&2; exit 75 ;;
esac

guest="$(cat <<'LINUX'
set -euo pipefail
umask 077
export PATH=/opt/mimi-go/bin:/usr/bin:/bin GOTOOLCHAIN=local GOENV=off
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
test "$(uname -sm)" = "Linux aarch64"
test -z "${SSH_AUTH_SOCK:-}"
if findmnt -rn -t virtiofs,9p | grep -q .; then exit 75; fi
. /etc/os-release
test "$ID:$VERSION_ID" = ubuntu:24.04
test "$(go version)" = "go version go1.25.0 linux/arm64"
test "$(go env GOOS GOARCH | paste -sd / -)" = linux/arm64
test "$(go env CGO_ENABLED)" = 1
root="$(mktemp -d /tmp/mimi-go.XXXXXXXX)"
trap 'rm -rf -- "$root"' EXIT
git init -q "$root/source"
cd "$root/source"
git index-pack --stdin >/dev/null
git read-tree --reset -u "$1"
test "$(git write-tree)" = "$1"
# Give go build a valid VCS root without copying any commit metadata.
snapshot="$(git -c user.name=CI -c user.email=ci@example.invalid commit-tree "$1" -m snapshot)"
git update-ref HEAD "$snapshot"
test -z "$(git status --porcelain --untracked-files=all)"
test "$(awk '$1=="go"{print $2}' go.mod)" = 1.25.0
stage() { printf 'go-stage %s %s\n' "$1" "$SECONDS"; }
stage format
git ls-files -z -- '*.go' | xargs -0 gofmt -l >"$root/unformatted"
test ! -s "$root/unformatted"
go mod tidy
git diff --exit-code --quiet -- go.mod go.sum
test -z "$(git status --porcelain --untracked-files=all -- go.mod go.sum)"
stage contract
bash scripts/check-mimi-protocol-contract.sh
stage vet
go vet ./...
stage test
go test ./... -count=1
stage linux
export CGO_ENABLED=0 GOARCH=amd64
go build -trimpath -ldflags "-s -w -X main.version=ci" -o "$root/agentd" ./cmd/agentd
go build -trimpath -ldflags "-s -w -X main.releaseVersion=ci" -o "$root/tray" ./cmd/mimi-remote-tray
GOARCH=arm64 go build -trimpath -o "$root/tray-arm64" ./cmd/mimi-remote-tray
stage windows
export GOOS=windows
go build -trimpath -ldflags "-s -w -X main.version=ci" -o "$root/agentd.exe" ./cmd/agentd
go build -trimpath -ldflags "-s -w -H=windowsgui" -o "$root/tray.exe" ./cmd/mimi-remote-tray
git diff --quiet HEAD --
stage complete
LINUX
)"
printf '%s\n' "$tree" | git pack-objects --quiet --stdout --revs |
  limactl shell --workdir=/tmp mimi-go -- timeout 850 bash -c "$guest" -- "$tree"
