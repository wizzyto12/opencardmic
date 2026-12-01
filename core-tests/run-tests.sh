#!/usr/bin/env bash
# Builds the Foundation-only sources plus their XCTest files with swiftc and runs them on Linux.
# Used because `swift test` could not discover swiftc on the WSL toolchain (it works on a normal install).
set -euo pipefail
cd "$(dirname "$0")"
SWIFTC=${SWIFTC:-/opt/swift/bin/swiftc}
OUT=${OUT:-/tmp/opencardmic-core-tests}
rm -rf "$OUT" && mkdir -p "$OUT"
python3 - "$OUT" <<'PY'
import re, sys, glob, os
out = sys.argv[1]
body = ["import XCTest", "@testable import OpenCardMic", ""]
cases = []
for path in sorted(glob.glob("Tests/OpenCardMicCoreTests/*.swift")):
    src = open(path).read()
    for m in re.finditer(r"final class (\w+): XCTestCase \{(.*?)\n\}\n", src, re.S):
        cls, cbody = m.group(1), m.group(2)
        entries = []
        for f in re.finditer(r"(@MainActor\s+)?func (test\w+)\(\)\s*(async)?", cbody):
            name = f.group(2)
            if f.group(3):
                entries.append(f'("{name}", asyncTest({cls}.{name}))')
            else:
                entries.append(f'("{name}", {cls}.{name})')
        body.append(f"extension {cls} {{ static var allTests: [(String, ({cls}) -> () throws -> Void)] {{ [{', '.join(entries)}] }} }}")
        cases.append(cls)
body.append("MainActor.assumeIsolated { XCTMain([" + ", ".join(f"testCase({c}.allTests)" for c in cases) + "]) }")
open(os.path.join(out, "main.swift"), "w").write("\n".join(body) + "\n")
PY
"$SWIFTC" -swift-version 5 -enable-testing -parse-as-library -wmo -module-name OpenCardMic Sources/OpenCardMic/*.swift \
  -emit-library -o "$OUT/libOpenCardMic.so" -emit-module -emit-module-path "$OUT/OpenCardMic.swiftmodule"
"$SWIFTC" -swift-version 5 -I "$OUT" -L "$OUT" -lOpenCardMic -module-name CoreTestsRunner \
  Tests/OpenCardMicCoreTests/*.swift "$OUT/main.swift" -o "$OUT/runner" -Xlinker -rpath -Xlinker "$OUT"
"$OUT/runner"
