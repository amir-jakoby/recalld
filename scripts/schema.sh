#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
snapshot=$(mktemp)
trap 'rm -f "$snapshot"' EXIT
# Strip the Swift multiline literal margin, preserving indentation within the SQL.
sed -n '/^        -- recalld Reference/,/^        """#$/ { /^        """#$/!{ s/^        //; p; }; }' Sources/RecalldCore/Schema.swift > "$snapshot"
grep -q '^CREATE TABLE IF NOT EXISTS metrics (' "$snapshot"
grep -q '^--    CREATE INDEX idx_mcp_audit_time ' "$snapshot"
case ${1:-} in
    --check) diff -u docs/SCHEMA.sql "$snapshot" ;;
    '') cat "$snapshot" > docs/SCHEMA.sql ;;
    *) echo "Usage: $0 [--check]" >&2; exit 2 ;;
esac
