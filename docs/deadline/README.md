# One selection, one deadline

The [timing tests](../../Tests/WideAwakeTests/ManualTimingTests.swift) suspend the actual controller and session manager using the project’s fake sleep guard, backstop and clock. The original implementation could leave its six-hour preparation window active after a close during startup. A stop during the first power query could also precede the creation of the session it needed to cancel.

| Observed sequence | Required result for a 15-minute selection |
| --- | --- |
| Turn off during the first observation | No sleep change, new session or pending journal entry |
| Close during observation, recovery setup or sleep hold | End exactly 900 seconds after the observed close |
| Close expires before the first observation or agent reply | No new sleep hold. Preserve any earlier recovery journal |
| An already issued hold finishes after expiry | Restore it or expose Retry on failure |
| Confirmation takes 47 seconds | 853 seconds remain |
| Confirmation takes 899 seconds | One second remains |
| Confirmation takes 900 or 1,200 seconds | No new interval. Restore normal sleep |
| Close while changing the selection, then reopen | No timer. The next selection can start normally |

The controller records the close synchronously at the observer callback and lets the in-flight start finish. Turning off or reopening invalidates that request in the manager even before it has created a session. The manager checks the saved generation, clamps the selected duration once, and charges time spent confirming the service against that duration. A failed restoration remains visible. See the [Swift actor reentrancy model](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md).

These are software checks with a local clock. They do not measure physical hinge latency, clock adjustments, an unexpected process exit during a transition or whether the OS will permit closed-lid operation on a specific machine.

## Repeat without installing

```sh
swift test --filter ManualTimingTests
WIDEAWAKE_CAPTURE_DIR="$(mktemp -d)" swift test --filter PanelPresentationTests
```

[Ready](panel-ready.png) · [Recovery in light appearance](recovery-light.png) · [Recovery in dark appearance](recovery-dark.png)

These images were rendered from the shipping panel code in this source tree with the native XCTest host on Apple silicon and Swift 6.4.2. The date and charge represent test inputs. The recovery example injects a refused restoration. Tests checked the enabled Retry control, the slider’s duration description and text contrast in both appearances. No privileged setting or physical lid was exercised. No screen-reader session was recorded.
