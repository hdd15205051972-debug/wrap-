#!/bin/bash
# The two programs the app runs, the same ones the reference project (warp-masque-bypass) uses:
#   usque 4.2.1     downloaded from its GitHub release, checked against pinned SHA-256s
#   sing-box 1.14.2 built from source with Go (only what the app uses; both Mac architectures)
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/vendor build/helpers

USQUE=4.2.1
if [[ ! -x build/helpers/usque ]]; then
  for arch in arm64 amd64; do
    name="usque_${USQUE}_darwin_${arch}.zip"
    curl -fLsS --retry 2 --connect-timeout 15 --max-time 120 "https://github.com/Diniboy1123/usque/releases/download/v$USQUE/$name" -o "build/vendor/$name"
    case "$arch" in
      arm64) expected=762e2dc875669566207a3c776a53dc6bb50770da25f90e1ab69fbc53e91f8da1 ;;
      amd64) expected=1eb41e34bf4cd0b81e06222ef844cea75eb56229a62fe29c07cf8e7bd253357d ;;
    esac
    actual=$(shasum -a 256 "build/vendor/$name" | awk '{print $1}')
    [[ "$actual" == "$expected" ]] || { echo "usque SHA-256 verification failed ($arch): $actual" >&2; exit 1; }
    rm -rf "build/vendor/usque-$arch"; mkdir -p "build/vendor/usque-$arch"
    ditto -x -k "build/vendor/$name" "build/vendor/usque-$arch"
  done
  lipo -create build/vendor/usque-arm64/usque build/vendor/usque-amd64/usque -output build/helpers/usque
  chmod 755 build/helpers/usque
  echo "Verified usque $USQUE"
fi

SINGBOX=1.14.2
if [[ ! -x build/helpers/sing-box ]]; then
  [[ -d build/vendor/sing-box ]] || git clone --quiet --depth 1 --branch "v$SINGBOX" https://github.com/SagerNet/sing-box.git build/vendor/sing-box
  for arch in arm64 amd64; do
    (cd build/vendor/sing-box && CGO_ENABLED=0 GOOS=darwin GOARCH=$arch go build -trimpath \
      -ldflags "-s -w -buildid= -X github.com/sagernet/sing-box/constant.Version=$SINGBOX" \
      -o "../sing-box-$arch" ./cmd/sing-box)
  done
  lipo -create build/vendor/sing-box-arm64 build/vendor/sing-box-amd64 -output build/helpers/sing-box
  chmod 755 build/helpers/sing-box
  cp build/vendor/sing-box/LICENSE build/helpers/SING-BOX-LICENSE.txt
  echo "Built sing-box $SINGBOX"
fi
