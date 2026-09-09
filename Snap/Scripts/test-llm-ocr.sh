#!/usr/bin/env bash

set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/snap-llm-ocr-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/llm-ocr-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT
mkdir -p "${TEMP_DIRECTORY}/home" "${TEMP_DIRECTORY}/diagnostics"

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
  -framework Combine \
  -framework Security \
  -framework CoreGraphics \
  -framework ImageIO \
  -module-cache-path "${TEMP_DIRECTORY}/module-cache" \
  "${ROOT}/snap/Models/LLMOCRConfiguration.swift" \
  "${ROOT}/snap/Models/LLMOCRPreferences.swift" \
  "${ROOT}/snap/Services/LLMOCRKeyStore.swift" \
  "${ROOT}/snap/Services/LLMOCRDiagnostics.swift" \
  "${ROOT}/snap/Services/OpenAITextRecognitionService.swift" \
  "${ROOT}/Tests/LLMOCRTests.swift" \
  -o "${OUTPUT}"

# Tests inject a mock URLSession, in-memory key storage, and a temporary logger.
# Keep even their disposable UserDefaults suites outside the user's preferences.
HOME="${TEMP_DIRECTORY}/home" CFFIXED_USER_HOME="${TEMP_DIRECTORY}/home" \
  SNAP_LLM_OCR_TEST_DIRECTORY="${TEMP_DIRECTORY}/diagnostics" "${OUTPUT}"
