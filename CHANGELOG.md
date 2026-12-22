# <span style="color:#109EFF">Changelog</span>

<!--
Template for a new release entry (copy below the heading, fill in, uncomment):

## v[Version] - YYYY-MM-DD

### Added
- Added

### Fixed
- Fixed

### Changed
- Changed

### Removed
- Removed
-->

## v20261226 - 2026-12-21

**Breaking change: back up your project first.** Control4 replaces the Kodi
device during this update, so its HDMI connection must be made again and
programming that used it needs checking.

To upgrade from v2.8 or earlier:

1. Back up the project in Composer.
1. Note which input Kodi's HDMI goes to, then disconnect it.
1. Update the driver, and restart Director when asked.
1. Connect **HDMI Out** on **Kodi Output** to the same input.
1. Check that Kodi is in the room's **Watch** list, then refresh Navigators.
1. Check any programming that used the Kodi device.

### Changed

- Kodi is now a media service instead of a media player, so Halo, touchscreens
  and the app can show what is playing.

- Picking Kodi in Watch goes straight to Now Playing. The driver now has three
  devices: rooms list one, and the media service and output switch are hidden.

- **Auto Room On** and **Auto Room Off** act on the driver's own room.

- New icon.

- Rebuilt on the Finite Labs driver template: `make build` packages the driver,
  stamps the version with the date and copies it to the test VM.

- Logging uses the template's **Log Mode** and **Log Level** properties instead
  of **Debug Mode**. Log Mode turns itself off after 3 hours.

- Requires Control4 OS 3.3.0 or later.

### Fixed

- WebSocket library updated from v15 to the template's v18: a reconnect reuses
  the same network binding instead of taking a new one, and a frame split across
  packets, a 64-bit frame length and server pings are all handled.
- A reconnect now waits for the old socket to finish closing instead of relying
  on the 5-second delay outlasting it.

### Added

- Now Playing with the title, show, season, episode, year and artwork.
- Skip, play and pause buttons that follow what Kodi is doing.
- Device icons in Composer.
- Tests for the JSON-RPC layer, notifications, commands, and the driver end to
  end (`make test`).
