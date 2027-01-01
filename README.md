<div align="center">

<img src="docs/images/icon.png" width="128" height="128" alt="tinyTouch app icon">

# tinyTouch for macOS

**Touch to sign in. A native Mac app for the tinyTouch fingerprint key.**

Set up, tune and keep an eye on your [tinyTouch](https://github.com/ZimengXiong/tinyTouch)
without ever opening Terminal.

![macOS 27+](https://img.shields.io/badge/macOS-27%2B-000000?logo=apple&logoColor=white)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![SwiftUI](https://img.shields.io/badge/UI-SwiftUI%20%C2%B7%20Liquid%20Glass-4A7BFF)
[![MIT License](https://img.shields.io/badge/license-MIT-8A4FFF)](LICENSE)

<br>

<a href="https://github.com/tarakanof/tinyTouch-mac/releases/latest"><img src="https://img.shields.io/github/v/release/tarakanof/tinyTouch-mac?label=Download%20for%20Mac&logo=apple&logoColor=white&color=4A7BFF&style=for-the-badge" alt="Download for Mac"></a>

<br>
<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.webp">
  <img src="docs/images/overview-light.webp" width="820" alt="The Overview tab: the sensor with its glowing ring, fingerprint and helper status, a notice about a partly enrolled finger, and recent activity">
</picture>

</div>

tinyTouch is an open-source fingerprint device by Zimeng Xiong. Touch the sensor and
it types your Mac password, or signs you in as a smart card. This app is its home on
the Mac: a guided setup, every device setting in one window, and a menu bar item that
tells you it's ready. It carries its own signed copy of the `tinytouch` CLI, so there
is nothing else to install.

## Highlights

<table>
<tr>
<td width="50%" valign="top">

### Set up in a few minutes

Connect tinyTouch, pick password entry or smart card, enroll a finger. The app checks
your password against your macOS account before it saves it.

</td>
<td width="50%">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/setup-dark.webp">
  <img src="docs/images/setup-light.webp" alt="Setup: choosing between Password (HID) and Smart Card (PIV)">
</picture>

</td>
</tr>
<tr>
<td width="50%">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/enroll-dark.webp">
  <img src="docs/images/enroll-light.webp" alt="Enrolling a finger: a ring fills as each of the four views is scanned">
</picture>

</td>
<td width="50%" valign="top">

### Enroll with guidance

A ring fills in as each view is scanned, with plain instructions for where to place
your finger next. Name your fingers so you know which is which.

</td>
</tr>
<tr>
<td width="50%" valign="top">

### Make the light yours

Choose the idle, match and no-match colors and effects, preview them live, and play
them on the device before you save.

</td>
<td width="50%">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/lighting-dark.webp">
  <img src="docs/images/lighting-light.webp" alt="Lighting: a live sensor preview, color and effect pickers, and the Apply bar with two changes">
</picture>

</td>
</tr>
<tr>
<td width="50%">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/prompt-dark.webp">
  <img src="docs/images/prompt-light.webp" alt="Sign-In settings with the touch prompt asking to save three settings">
</picture>

</td>
<td width="50%" valign="top">

### One touch saves it all

Changes wait in a floating Apply bar. When you're done, one touch on the sensor
saves every one of them.

</td>
</tr>
<tr>
<td width="50%" valign="top">

### See every touch

Activity shows each touch and what it led to, from match to typed password, with
search and filters.

</td>
<td width="50%">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/activity-dark.webp">
  <img src="docs/images/activity-light.webp" alt="Activity: touches grouped with what followed them, filterable by type">
</picture>

</td>
</tr>
</table>

### And more

- **Menu bar status.** See the mode, enrolled fingers and helper state at a glance,
  and jump to the tab you need.
- **Several Macs.** Name the computers registered on your tinyTouch and remove the
  ones you no longer use.
- **Works in the background.** Password entry keeps working with the window closed;
  the background helper runs on its own.
- **The CLI included.** Add the `tinytouch` command to your shell from the Application
  settings. It
  runs the copy inside the app, so it updates with the app.

## Get started

**You need** a Mac with Apple silicon running macOS 27, and a tinyTouch with its
firmware flashed. The app doesn't flash firmware: build, flash and update the device
as upstream describes in its [setup guide](https://docs.tinytouch.dev/customer/setup).

### Install

1. Download `tinyTouch-<version>.dmg` from the
   [latest release](https://github.com/tarakanof/tinyTouch-mac/releases/latest).
2. Open the disk image and drag **tinyTouch** onto **Applications**.
3. Open **tinyTouch** from Applications. If you open it straight from the disk
   image instead, it offers to move itself to Applications first.
4. Connect your tinyTouch with a USB data cable and follow the setup: choose
   password entry or smart card, then enroll a finger.

The app is signed with Developer ID and notarized by Apple, so it opens without
security warnings. Everything it needs, including the `tinytouch` command-line tool,
is inside the app.

### Update

tinyTouch updates itself. It checks for a new version once a day and asks before
installing it, or choose **Check for Updates…** in the app menu or on the About
page. Every update is signed and verified before it's installed. Your fingerprints,
settings and saved password stay as they are, and the background helper moves to
the new version on its own.

Version 0.2.0 can't update itself: download the latest disk image once, quit
tinyTouch from its menu bar item, and drag the new **tinyTouch** onto
**Applications**, replacing the old one.

### Build from source

See [Building](docs/building.md).

## Documentation

- [Building](docs/building.md): requirements, signing, releases, the CLI submodule
  and the bundle layout.
- [Using the app](docs/using.md): setup, saving changes, names, the background helper.
- [Architecture](docs/architecture.md): how the app drives the CLI, and why.
- [Development](docs/development.md): tests, demo mode and screenshots.

## About

tinyTouch for macOS is an independent project by Dmitrii Tarakanov and is not part of
upstream [tinyTouch](https://github.com/ZimengXiong/tinyTouch). Released under the
[MIT License](LICENSE).
