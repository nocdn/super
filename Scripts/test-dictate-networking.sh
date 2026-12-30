#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-networking-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-networking-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -framework AVFoundation \
  -framework Combine \
  -framework Network \
  -framework Security \
  -framework Speech \
  -framework SwiftUI \
  "${ROOT}/Super/DictatePreferences.swift" \
  "${ROOT}/Super/DictateDictionaryService.swift" \
  "${ROOT}/Super/SuperLog.swift" \
  "${ROOT}/Super/DictateTranscriptionClient.swift" \
  "${ROOT}/Super/DictateWAVPieces.swift" \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateAssemblyAILiveUpload.swift" \
  "${ROOT}/Super/DictateAssemblyAIRealtime.swift" \
  "${ROOT}/Super/DictateRealtimeStream.swift" \
  "${ROOT}/Super/DictateFishAudio.swift" \
  "${ROOT}/Super/DictateElevenLabs.swift" \
  "${ROOT}/Super/DictateGemini.swift" \
  "${ROOT}/Super/DictateCloudCleanup.swift" \
  "${ROOT}/Super/DictateS1Mini.swift" \
  "${ROOT}/Super/DictateParakeet.swift" \
  "${ROOT}/Super/DictateLocalModelResidency.swift" \
  "${ROOT}/Super/DictatePhonon.swift" \
  "${ROOT}/Super/DictateBark.swift" \
  "${ROOT}/Super/DictateGranite.swift" \
  "${ROOT}/Super/DictateCohere.swift" \
  "${ROOT}/Super/DictateCohereProcess.swift" \
  "${ROOT}/Super/DictateGraniteSetup.swift" \
  "${ROOT}/Super/DictateWorkerDeadline.swift" \
  "${ROOT}/Super/DictateGraniteProcess.swift" \
  "${ROOT}/Super/DictateGraniteStream.swift" \
  "${ROOT}/Super/DictateLocalChunkedTranscription.swift" \
  "${ROOT}/Super/DictateFileDownload.swift" \
  "${ROOT}/Super/DictateAppleSpeech.swift" \
  "${ROOT}/Super/DictateFocusedText.swift" \
  "${ROOT}/Tests/DictateNetworkingTests.swift" \
  "${ROOT}/Tests/MicrosoftMAIRealtimeMock.swift" \
  "${ROOT}/Tests/FishAudioRealtimeMock.swift" \
  "${ROOT}/Tests/GeminiRealtimeMock.swift" \
  "${ROOT}/Tests/AssemblyAIRealtimeMock.swift" \
  "${ROOT}/Tests/AssemblyAIRealtimeManualMock.swift" \
  "${ROOT}/Tests/AssemblyAIDictationLiveMock.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
