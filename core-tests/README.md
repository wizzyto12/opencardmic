# core-tests

This harness runs the iPhone app's Foundation-only tests on Linux. Files in `Sources/OpenCardMic` and `Tests/OpenCardMicCoreTests` link back to `app/`. Edit them there; the harness uses the same code.

The module name is `OpenCardMic`, so the app's tests can keep `@testable import OpenCardMic`.

Run from this directory:

    ./run-tests.sh        # swiftc + XCTest, no SwiftPM (swift test could not find swiftc on the WSL toolchain)
    swift test            # works on a normal Swift install

These tests do not cover UI, CoreBluetooth, Security or URLSession code. Testing `SyncController`, `CardSession`, `Uploader` and the views needs an iOS build.
