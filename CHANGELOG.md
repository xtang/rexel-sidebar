# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [0.2.0] — 2026-12-17

### Added
- `rexel-sidebar-peek` (`SPC`) to display the block at point in the main
  window without leaving `*Rex*`.
- `rexel-sidebar-split` (`s`) to open the block at point in a new split
  beside the main window.
- `rexel-sidebar-toggle-focus` to switch focus between `*Rex*` and the
  most recently used main window.
- `rexel-sidebar-help` (`?`) to display a live key binding summary.
- `rexel-sidebar-error-face` and inline host connection error display
  with full error messages in `help-echo` tooltips.
- Informative `help-echo` tooltips on host, session, and block rows.
- `rexel-sidebar-unload-function` for clean `unload-feature` teardown.

### Changed
- `rexel-sidebar-next-attention` now treats `done` statuses as unread
  until viewed, sorts blocks within the same urgency level oldest-waiting
  first, reports the reason and remaining waiting count in the echo area,
  and offers to restore the pre-triage window layout once every waiting
  block has been handled.
- `rexel-sidebar-block-display-action` now defaults to targeting the most
  recently used non-side main window, avoiding other side windows.
- Managed side windows now set `preserve-size` so `balance-windows` keeps
  the sidebar dimensions intact.
- `rexel-sidebar-mode` now disables line numbers, line wrapping, and
  non-selected-window cursors for cleaner rendering.

### Fixed
- Multi-window rendering now preserves `window-point` and line-based
  `window-start` across all windows displaying `*Rex*`, and minimally
  scrolls unselected sidebar windows to follow the active block.

## [0.1.0] — 2026-12-17

### Added
- Initial release of `rexel-sidebar`, built strictly on `rexel` 0.8.0's
  public API and `ghostel` 0.69.0's program status helpers.
- `rexel-sidebar-toggle`, `rexel-sidebar`, and `rexel-sidebar-mode`
  listing hosts, sessions (attached and detached), and terminal blocks.
- Event-driven live updates for sessions, processes, OSC 7501 program
  statuses (including detached blocks), unread bells, and active block
  highlighting.
- Collapsed session status roll-up, `rexel-sidebar-next-attention`,
  session/tab/block actions (attach, sync layout, detach, create, rename,
  move tab, close, destroy, disconnect), semantic faces, and pluggable
  icon/label hooks.
