#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-agent-quota-usage-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/AgentQuotaUsageClient.swift" \
  "${ROOT}/Tests/AgentQuotaUsageClientTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
