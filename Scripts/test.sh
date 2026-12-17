#!/usr/bin/env bash
set -euo pipefail

# Прогоняет тесты; аргументы уходят в `swift test` (например, --filter Finalizer).

cd "$(dirname "$0")/.."

# Без Xcode.app Testing.framework лежит вне путей поиска SwiftPM.
DEV="$(xcode-select -p)"
FLAGS=()
if [[ "$DEV" == */CommandLineTools ]]; then
    FRAMEWORKS="$DEV/Library/Developer/Frameworks"
    FLAGS=(
        -Xswiftc -F -Xswiftc "$FRAMEWORKS"
        -Xlinker -F -Xlinker "$FRAMEWORKS"
        -Xlinker -rpath -Xlinker "$FRAMEWORKS"
        -Xlinker -rpath -Xlinker "$DEV/Library/Developer/usr/lib"
    )
fi

swift test ${FLAGS[@]+"${FLAGS[@]}"} "$@"
