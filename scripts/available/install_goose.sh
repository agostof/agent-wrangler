#!/usr/bin/env bash
set -euo pipefail

curl -fsSL \
  https://github.com/aaif-goose/goose/releases/download/stable/download_cli.sh \
  | sudo env CONFIGURE=false GOOSE_BIN_DIR=/usr/local/bin bash
