# Changelog

All notable changes to RadioProp are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.12.0] - 2027-01-02

### Added
- *Download terrain*: type a ZIP code or coordinates and the app fetches the right
  USGS elevation tiles and opens them. *Standard* (a height every 100 ft) or
  *High* detail (every 34 ft). Interrupted downloads carry on where they
  stopped. Files are kept for offline use and can be deleted on the Terrain tab.
- Choose up to four tiles to download on a little map. Those within 10 miles, and the
  map on screen, are picked to begin with.
- *Meshtastic* and *MeshCore* in the band list, with their US presets, 915 MHz
  antennas, foliage loss, receiver sensitivity and power limit.
- *Download that area* when a GPS pin is off the map. The pin drops by itself once
  the new map is loaded.
- *View > Mouse and trackpad*: how fast looking around, the wheel, pinching and
  two-finger swipes are. Swiping can be turned off.

### Changed
- Drag with the left mouse button to pan, in place of the middle one, so a trackpad
  can do it too. The right button still looks around, and dragging a station still
  moves it. Clicks on the map now count when the button is let go, so a drag never
  drops a station or opens a link.
- Swiping two fingers up or down on a Mac trackpad zooms at a quarter of the speed.
- Gaps in a tile that has land at sea level are taken as open sea, without trees,
  so island and coastal tiles such as Honolulu's now open.

## [0.11.0] - Unreleased

### Changed
- Opening a downloaded tile loads the whole tile, with every elevation sample, in
  place of a square of up to 50 miles thinned out to about a million samples. A
  1/3 arc-second USGS tile (55 x 69 miles) keeps a sample every 34 ft, and
  every calculation uses them all. Several tiles at once are thinned only as
  much as needed to stay near 480 MB.
- The 3D view draws the whole map coarsely and a patch around the view sharply,
  down to every sample when close in.
- A progress bar with the time left shows while a map loads.
- The app starts by asking for elevation data instead of opening a sample map.
- `--selfcheck` uses practice terrain.

### Added
- Ground elevation beside station tags and GPS pins, and at a hill that blocks a
  link, whose red cross now sits in a warning triangle. *View > Elevations on
  tags and obstructions* turns the numbers off.

### Fixed
- Coordinates off the map now say how far off they are and in which direction and,
  unless coordinates are hidden, which USGS tile covers them. USGS names a tile
  after its *north*-west corner, so the tile next door is easily downloaded.
- Zooming with a Mac trackpad: pinch, or scroll up and down with two fingers.
  Both also change the flying speed.

### Removed
- The *Choose the area to load* window (center and size): no longer needed.
- The Augusta County sample map and its button. The tests still use it; the
  app does not ship it. A saved session that had the sample open starts at the
  welcome screen instead.

## [0.10.0] - 2026-12-17

First public test release. Formerly *GMRS Coverage Planner*.

### Added
- 2 meter and 70 cm amateur bands alongside GMRS, with band-specific antennas
  (including J-pole and dual-band mobile whip), cable loss and foliage loss.
- Repeater planning for every band, with a *No repeater* comparison column.
- Stations keep their GPS position when another map is loaded; stations outside
  the map are set aside until a covering map is loaded.
- Radio model, coverage engine, terrain data and file import in C++ (GDExtension).
- Installers: Windows zip, `.deb` (Debian 13, Ubuntu 26.04, Linux Mint 22.3),
  `.rpm` (Fedora 45) and a universal macOS `.dmg`, built by GitHub Actions.
- New app icon.

### Changed
- Renamed to RadioProp. Saved settings are carried over from the old name.
- *Person* is now *Station*; section headings in the side panel stand out more.
- Every station starts at 5 W.
- `--selfcheck` also works with `--headless`.

[0.12.0]: https://github.com/JamesBurnettZ/radioprop/releases/tag/v0.12.0
[0.11.0]: https://github.com/JamesBurnettZ/radioprop/releases/tag/v0.11.0
[0.10.0]: https://github.com/JamesBurnettZ/radioprop/releases/tag/v0.10.0
