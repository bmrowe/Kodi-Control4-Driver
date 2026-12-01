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

## Unreleased

### Changed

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

- Device icons in Composer.
- Tests for the JSON-RPC layer, notifications, commands, and the driver end to
  end (`make test`).
