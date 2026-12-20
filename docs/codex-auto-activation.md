---
summary: "Opt-in, local Codex auto-activation and hourly macOS wake scheduling."
read_when:
  - Changing automatic Codex messages or hourly system wake scheduling
---

# Codex auto-activation

In Settings → Providers → Codex → Codex auto-activation, select the accounts to check.
No GitHub account or hosted service is needed. Credentials remain in the existing Codex homes.
The feature is opt-in because it sends real model requests and can wake the computer.

- Each enabled account is checked hourly while CodexBar is running, and immediately after waking
  (with a short network recovery delay). Check now performs a read-only probe.
- Check and activate now evaluates the same policy immediately; it does not force a message into an active window.
- Fresh zero-use windows are confirmed by a second read before sending one minimal message. Both ordinary
  resets and observed early resets to zero are eligible, without predicting when the next reset will happen.
- Warmup allows eight seconds per quota RPC. Timeouts and closed CLI pipes retry the failed
  read after 5, 20 and 60 seconds. Each initial read, confirmation and post-send verification
  has its own limit. A failed verification never replays the message. Provider rejections and
  login errors do not trigger these retries. Manual and scheduled checks cannot overlap.
- A nonzero active window does not need activation. Exhausted, missing, malformed or synthetic quotas never
  authorize a send. A reset between two checks that the backend does not expose cannot be inferred reliably.
- An attempt is persisted atomically before launching Codex. Timeouts or crashes are treated as uncertain;
  the next observation is adopted without resending. Attempts and consent are isolated by remote workspace ID;
  duplicate homes for the same workspace share the same record and never produce duplicate turns.
- A completed message is reported separately from a verified advance of the returned reset timestamp.
  Neither a small usage increase nor a successful subprocess alone proves countdown activation.
- Uses Codex CLI with `--ignore-user-config`, `--ignore-rules`, `--ephemeral`, read-only sandbox and disabled
  tools. Install a current Codex CLI supporting these flags (locally verified against 0.153.2).
- A managed workspace different from its auth file's default fails closed. Reauthenticate that account into
  the desired workspace; auto-activation never rewrites or borrows another account's authentication.

## Hourly wake

Enable Wake this Mac every hour, then approve the helper in macOS System Settings → General → Login Items &
Extensions if requested. Enable CodexBar's existing Launch at Login setting for normal startup convenience.
Keep the app running and the user logged in. This does not unlock the screen or log in after a reboot.

The bundled `CodexBarWakeHelper` is registered using `SMAppService`. It runs as root and only schedules
three upcoming hourly wake events through IOKit. It replenishes the queue every minute while awake.
There is no IPC command execution, no token access, and no modification of global sleep preferences.
An hourly wake may light the display. AC power and an open laptop lid are the supported initial test setup;
closed-lid, battery, hibernation, shutdown and offline operation are not guaranteed.

Disabling the service unregisters it; its termination handler cancels only events owned by
`com.steipete.codexbar.hourly-wake`. A forcibly killed helper may leave up to three already scheduled events;
it does not clear other applications' schedules. Quitting CodexBar does not unregister an explicitly enabled
wake service: disable it in settings when no longer needed.

Check the OS schedule with `pmset -g sched`. Check actual sleep/wake history with `pmset -g log`.
The UI reports the next recorded wake separately from service approval; registration is not proof of waking.
During checks, a temporary idle-sleep assertion keeps the request alive. On completion it is released;
CodexBar never forces sleep while the user or another app is working.

## State and diagnostics

`~/Library/Application Support/CodexBar/codex-warmup.json` contains per-account opt-in settings, deduplication
state and the latest check result. It contains no tokens. Read/write errors pause auto-activation.
Local unified logs use category `codex-warmup` and report actual usage and reset timestamps without account
identifiers, credentials or raw provider error bodies. Use the per-account settings rows for attribution.

## Validation

Run `swift test --filter CodexWarmup`, `make test`, and `make check`.
Tests use synthetic credentials/state only; they never register a daemon or request system sleep.
An explicitly requested real-account probe is available with:

```sh
CODEXBAR_WARMUP_LIVE=1 CODEXBAR_ALLOW_TEST_KEYCHAIN_ACCESS=1 swift test --filter CodexWarmupLiveTests
```

Add `CODEXBAR_WARMUP_LIVE_SEND=1` only when authorizing one real, quota-consuming message.
The probe prints quota fields and verification outcomes, not credentials or account identity.
For physical wake acceptance, approve the helper, confirm its next wake with `pmset -g sched`, put the Mac
to sleep before that time, and compare the OS wake log with the subsequent real quota-check log.
The hourly poll can detect a reset up to roughly one hour later, plus network/execution delay.
