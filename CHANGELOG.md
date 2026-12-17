# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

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
