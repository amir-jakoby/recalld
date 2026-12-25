#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Scan comments, strings and qualified imports too. Treat unreadable sources as failure.
if LC_ALL=C grep -rEn 'URLSession|(^|[^[:alnum:]_])Network([^[:alnum:]_]|$)|PrivateCloudComputeLanguageModel' Sources; then
    echo "Forbidden networking or cloud inference API in Sources" >&2
    exit 1
else
    status=$?
    [[ $status == 1 ]] || exit "$status"
fi
