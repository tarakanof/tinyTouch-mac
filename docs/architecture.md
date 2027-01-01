# How tinyTouch for macOS works

The design behind the code. Comments in the source only mark spots where a small edit
would break something; the reasons live here.

## The CLI boundary

The app runs the `tinytouch` CLI bundled inside it. Debug builds also accept an
installed one. The CLI owns the serial protocol, the HID helper lease and Keychain, so
the app never opens the port itself.

- Release builds run only the bundled CLI, and only while `CLI.trusted` finds it signed
  as `com.tinytouch.cli` by the app's own team. Every command checks again just before
  it starts, because the app can be replaced while a command is queued. `build-app.sh`
  checks the same requirement, so a build the app would refuse fails early.
- The CLI gets a fixed environment (`CLI.childEnvironment`), not the app's own.

- The serial port is exclusive. `CLI.run` queues commands so they never overlap;
  `CLI.runDetached` skips the queue and is only for commands that never touch the
  device (`ports`, `--version`, `config list`).
- Every device command pauses the HID helper, and with it password entry. A full
  refresh reads only what the menu and Overview need. Other tabs load their own data
  when they open, and Overview reads the log once per visit.
- Settings are decoded from the raw status, which saves a second device command.
- Output lines reach `onLine` in order within a stream, and all of them have been
  handled by the time the run returns.

### Cancelling

Cancelling sends one SIGINT, which lets the CLI clean up, for example by removing a
partial enrollment. It then exits with status 130. A command that exits with 0 counts
as done even when it was cancelled, because it did change the device.

`Subprocess` reads both pipes to end-of-file, so output that arrives as the child exits
is neither lost nor reordered. Something the child started can hold the pipes open, so
reading stops two seconds after the child exits.

## Finding the device

`PortWatcher` listens to IOKit for the same `IOSerialBSDClient` class the CLI scans.
The store waits a second after a change, so that a reconnecting device can finish
enumerating. A device that disappears is marked disconnected even while a
command runs. One that appears while a command runs is looked for once the app is idle,
because that command, such as setup waiting for a reconnect, owns the port.

The port list holds every USB serial device. Only a port that answered as tinyTouch
before, or that the person picked, is known to be one. When a known port doesn't
answer, the app shows the error; when only unknown ports fail, it shows
"disconnected".

## Refreshing

Discovery, status, fingerprints and helper health are shared by the whole app.
`refreshAll` runs once at a time: a caller that arrives during a full refresh waits for
it instead of starting another, and the refresh keeps going if a view stops waiting. A
port change waits for a running refresh and then scans again, because the change may be
newer than that refresh's scan.

The Computers and Activity reads belong to their tab. Leaving the tab cancels them, so
a queued read never reaches the device.

Refreshes nobody asked for are quiet: they never raise an alert.

## Touch prompts

The CLI prints nothing when a touch is accepted. The prompt of a command sent through
`DeviceStore.device` therefore moves through three phases:

1. `waiting`: the CLI asked for a finger.
2. `finishing`: the CLI printed something else. The touch is over, accepted or not,
   and only the exit status will say which.
3. `approved`: the command succeeded. The prompt shows this briefly, then goes away.

A `reconnect` prompt stays up until the command ends.

Such a prompt has an `owner`, the command that put it up and the only one that may change
or end it. Without it, a read queued behind an approval would produce output that
changes the approval's prompt. Only one approval runs at a time, because the sheet
could not cancel a second one queued behind it.

Setup's touch prompt has no owner and skips the last two phases: the next app event, or
any output that isn't about the touch, clears it, because setup shows its own progress.

`approvalTask`, `enrollmentRun` and `setupRun` each hold the CLI run itself, so
cancelling one interrupts that command and never the refreshes that follow it.

## Saving settings

`DeviceStore.writes(for:)` turns staged edits into `tinytouch config` commands with one
touch each. The CLI writes several settings in one session; the lighting mode (`led`)
has its own device checks and is saved alone.

`LEDPreset.settings` mirrors `LED_PRESETS` in the CLI, so a theme can be staged with
other edits instead of being saved by `tinytouch led preset`.

`tinytouch mode` saves the mode, then waits for a reconnect before it installs or
removes what the mode needs on this Mac. Cancelling or failing during that wait leaves
the mode saved on the device, so the app says so and reads the status again.

## Setup

Setup runs `tinytouch setup --skip-enroll` in app mode; the app enrolls fingers itself.
It is done only once the device has been read again, because the next page depends on
the enrolled fingers.

`setupRun` is the run that owns `setupPhase`. Leaving setup clears it, so a run that is
still finishing can't report into a setup started later.

An installed helper means setup already ran, possibly from the CLI, so the app skips
the welcome flow.

macOS itself asks for authorization when the CLI pairs a smart card, so the app never
handles the administrator password.

Passwords are checked against the macOS account before they are saved, because a typo
would be typed at the lock screen. A wrong guess counts as a failed sign-in attempt.
Leaving the page or closing the sheet during the check must not save the password.
Password fields are cleared when they are submitted or left.

## Enrollment

Each of the four views is scanned twice. The device reports nothing after the last
scan, so the CLI exiting cleanly is what completes enrollment.

## The background helper

`migrateHelperIfNeeded` runs once per launch. It reinstalls the helper when the helper
runs another CLI, such as a standalone one, or when this build hasn't installed it yet:
after an in-place update the running helper keeps the replaced CLI loaded, and a new
CLI may install the service differently. `helperBuild` in the preferences records the
build that last installed the helper, and is written only after the CLI succeeds. It is
missing after an update from 0.2.0.

This works without a prompt only when Keychain already trusts the bundled CLI's
signature. Otherwise the app asks for the login password. Any other failure leaves the
old helper running, and **Repair** reports the reason.

## Names

Finger names follow the inventory. A slot emptied here, from another Mac or with the
CLI must not hand its name to the next finger enrolled in it, so names of empty slots
are dropped after every complete inventory.

## CLI output the app parses

| Command | Example line | Parsed by |
|---|---|---|
| `fingers` | `Finger 1: Enrolled: 4 fingerprint views.` A full inventory ends with a `Space for …` line. | `FingerInventory` |
| `computers` | `HID computers (1 of 8):`, then the IDs. `(this Mac)` follows the ID whose pairing key is in this Mac's Keychain. | `HostList` |
| `logs` | `LOG ms=83368 event=finger_matched value=1` | `DeviceEvent` |
| `enroll` | `Finger 2: View 1 of 4.` | `EnrollmentProgress` |
| `mode` | A line ending in `mode was selected.` means the device stored the mode. | `TouchPrompt` |
| `--app …` | `@tinytouch {json}` | `handleSetup`, `installHelper` |

An event's `value` is a fingerprint template only for some events. `piv_crypto_ok`, for
one, logs the smart card key it used.

Activity folds a touch and the match, password or smart card events that follow it
within 15 seconds into one row. The row's title is its most telling event: a failure
first, then how far the touch got.

## Interface

- Toolbar items keep a constant width. The toolbar measures an item once and moves it
  into the overflow menu if it grows, so the spinner replaces the connection dot.
- Every section has a toolbar item, which keeps the title bar at one height.
- Color belongs to the sidebar and page headers; form rows stay monochrome.
- `Updater` mirrors two Sparkle settings that Sparkle's own windows can also change.
