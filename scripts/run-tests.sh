#!/bin/bash
# Run every offline test suite (the ./test*.sh scripts and the Python unit tests), carry on after a failure,
# and print a summary. Exit status is non-zero if any suite failed. Used by CI; also works locally on a Mac.
#
#   scripts/run-tests.sh                       # macOS host, exactly as DEVELOPMENT.md runs them
#   scripts/run-tests.sh --tvos-simulator UDID # the same Swift suites compiled for tvOS and run in a booted
#                                              # tvOS Simulator with `simctl spawn` (Python suites are skipped)
#
# The Swift suites are plain executables with precondition checks, not XCTest bundles, so the project has no
# test target for `xcodebuild test`. Each suite stops at its first failing check.
# BEEB_TEST_SKIP="test-foo.sh test-bar.sh" skips suites by script name.
set -uo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

mode=macos
if [ "${1:-}" = --tvos-simulator ]; then
  mode=tvos; udid=${2:?simulator UDID}
  export BEEB_TEST_DIR="$PWD/build/tests-tvos"
  shim="$PWD/build/tvos-shim"; mkdir -p "$shim" "$BEEB_TEST_DIR"
  sdk_version=$(/usr/bin/xcrun --sdk appletvsimulator --show-sdk-version)
  export BEEB_SIM_UDID=$udid BEEB_SIM_TARGET="$(uname -m)-apple-tvos${sdk_version}-simulator"
  # The test scripts call `xcrun swiftc … -o <binary>` and then run <binary>. This xcrun shim compiles for the
  # tvOS Simulator instead and leaves a small launcher at <binary> that runs the real one with `simctl spawn`.
  # Spawned processes don't share our working directory, so existing relative file arguments are made absolute.
  cat > "$shim/xcrun" <<'EOF'
#!/bin/bash
[ "${1:-}" = swiftc ] || exec /usr/bin/xcrun "$@"
shift; args=(); out=
while [ $# -gt 0 ]; do
  if [ "$1" = -o ]; then out=$2; shift 2; else args+=("$1"); shift; fi
done
/usr/bin/xcrun --sdk appletvsimulator swiftc -target "$BEEB_SIM_TARGET" "${args[@]}" -o "$out.tvos" || exit
cat > "$out" <<LAUNCH
#!/bin/bash
args=()
for a in "\$@"; do if [ -e "\$a" ]; then args+=("\$PWD/\$a"); else args+=("\$a"); fi; done
exec /usr/bin/xcrun simctl spawn "$BEEB_SIM_UDID" "$out.tvos" "\${args[@]}"
LAUNCH
chmod +x "$out"
EOF
  chmod +x "$shim/xcrun"
  export PATH="$shim:$PATH"
  # Spawned processes start in the simulator's data folder, so suites that open repository files by relative path
  # (e.g. BeebHD/CatalogueSeed.plist) find them through links there.
  simdata="$HOME/Library/Developer/CoreSimulator/Devices/$udid/data"
  for dir in BeebHD Shared Tests TopShelf; do [ -e "$simdata/$dir" ] || ln -s "$PWD/$dir" "$simdata/$dir"; done
fi

logs="$PWD/build/test-logs-$mode"; mkdir -p "$logs"
pass=(); fail=(); skip=()
summary=$'| Suite | Result | Time |\n|---|---|---|\n'
record() { # name result seconds
  summary+="| $1 | $2 | ${3}s |"$'\n'
  case $2 in pass) pass+=("$1");; fail) fail+=("$1");; *) skip+=("$1");; esac
}

for script in test.sh test-*.sh; do
  if [[ " ${BEEB_TEST_SKIP:-} " == *" $script "* ]]; then record "$script" skipped 0; continue; fi
  echo "::group::$script"
  start=$SECONDS
  if bash "./$script" 2>&1 | tee "$logs/$script.log"; then result=pass; else result=fail; fi
  echo "::endgroup::"
  if [ $result = fail ]; then
    # The failing check if there is one, else the end of the log (a crash, a hang killed by a timeout, …).
    detail=$(grep -E 'Fatal error|Precondition failed|error:' "$logs/$script.log" | head -3)
    [ -n "$detail" ] || detail=$(tail -n 4 "$logs/$script.log")
    echo "::error title=$script failed ($mode)::$(printf '%s' "$detail" | tr '\n' ' ' | cut -c1-900)"
  fi
  # Timing-based suites: show the measured time, to see how close CI runs to the budget.
  timing=$(grep -h 'Cached worker:' "$logs/$script.log" | head -1)
  [ -n "$timing" ] && echo "::notice title=$script timing ($mode)::$timing"
  record "$script" $result $((SECONDS - start))
done

if [ $mode = macos ]; then
  python=python3
  [ -x .venv-setup/bin/python ] && python=.venv-setup/bin/python
  for t in Tests/test_public_release.py Tests/test_unsigned_ipa.py Tests/test_setup_helper.py; do
    name=$(basename "$t")
    if [ $t = Tests/test_setup_helper.py ] && ! $python -c 'import yaml, cryptography' 2>/dev/null; then
      record "$name" "skipped (needs scripts/requirements-setup.txt)" 0; continue
    fi
    echo "::group::$name"
    start=$SECONDS
    if $python "$t" -v 2>&1 | tee "$logs/$name.log"; then result=pass; else result=fail; fi
    echo "::endgroup::"
    [ $result = fail ] && echo "::error title=$name failed::$(grep -E '^(FAIL|ERROR):|Error' "$logs/$name.log" | head -3 | tr '\n' ' ' | cut -c1-900)"
    ran=$(grep -Eo '^Ran [0-9]+ tests?' "$logs/$name.log" | tail -1)
    record "$name${ran:+ ($ran)}" $result $((SECONDS - start))
  done
fi

printf '\n%s\n' "$summary"
echo "passed ${#pass[@]}, failed ${#fail[@]}, skipped ${#skip[@]} (mode: $mode)"
echo "::notice title=Tests ($mode)::passed ${#pass[@]}: ${pass[*]:-none} | failed ${#fail[@]}: ${fail[*]:-none} | skipped ${#skip[@]}: ${skip[*]:-none}"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  { echo "### Tests ($mode): ${#pass[@]} passed, ${#fail[@]} failed, ${#skip[@]} skipped"; echo; echo "$summary"; } >> "$GITHUB_STEP_SUMMARY"
fi
[ ${#fail[@]} -eq 0 ]
