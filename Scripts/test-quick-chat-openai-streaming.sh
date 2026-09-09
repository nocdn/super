#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-quick-chat-openai-streaming-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/quick-chat-openai-streaming-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -default-isolation MainActor \
  -strict-concurrency=complete \
  -warn-concurrency \
  -warnings-as-errors \
  -enable-upcoming-feature DisableOutwardActorInference \
  -enable-upcoming-feature InferSendableFromCaptures \
  -enable-upcoming-feature GlobalActorIsolatedTypesUsability \
  -enable-upcoming-feature InferIsolatedConformances \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  "${ROOT}/Super/QuickChat/QuickChatConfiguration.swift" \
  "${ROOT}/Super/QuickChat/QuickChatDateTimeTool.swift" \
  "${ROOT}/Super/QuickChat/FirecrawlWebClient.swift" \
  "${ROOT}/Super/QuickChat/ParallelWebClient.swift" \
  "${ROOT}/Super/QuickChat/QuickChatClient.swift" \
  "${ROOT}/Tests/QuickChatOpenAIStreamingTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
