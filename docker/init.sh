#!/usr/bin/env bash
set -Eeuo pipefail
exec /bin/bash "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/install.sh" "$@"