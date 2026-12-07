#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
test_dir="${BEEB_TEST_DIR:-$PWD/build/tests}"
mkdir -p "$test_dir"
# CatalogueIndex.swift also holds the "Because you watched" rows, which use HomeRow (Discovery) and WatchRecord (WatchHistory).
xcrun swiftc -O -module-cache-path "$test_dir/ModuleCache" Shared/LiveChannels.swift BeebHD/BBCService.swift BeebHD/Catalogue.swift BeebHD/Discovery.swift BeebHD/Profiles.swift BeebHD/WatchHistory.swift BeebHD/CatalogueIndex.swift Tests/SearchPerformanceTests.swift -o "$test_dir/search-performance"
"$test_dir/search-performance" "$@"
