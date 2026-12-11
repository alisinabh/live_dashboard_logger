# Changelog

All notable changes to this project are documented in this file. The format
is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## v0.1.0

The backend is rewritten as a native Erlang `:logger` handler, the page has
new controls, and setup is a single line in the router.

To upgrade from 0.0.x, make sure the application uses Phoenix 1.8 and Phoenix
LiveView 1.1 or later, change the requirement to `~> 0.1.0`, and remove
`on_mount: [LiveDashboardLogger.Hooks]` from the `live_dashboard` route. The
last step is optional for now: the hook still exists and does nothing.

### Changed

- **Requires Phoenix 1.8 and Phoenix LiveView 1.1 or later.** 0.0.3 also
  accepted Phoenix 1.7 and LiveView 1.0. The page's script is a colocated
  hook, which needs both.
- **Setup is one step.** Adding `live_logs: LiveDashboardLogger` to
  `additional_pages` is enough. The `on_mount: [LiveDashboardLogger.Hooks]`
  line that 0.0.3 required is no longer needed. `LiveDashboardLogger.Hooks`
  is deprecated: it remains as a no-op so that existing routers keep working,
  and will be removed in a later release.
- **Level names in the output are the real Logger levels.** `[warn]` is now
  `[warning]`, and `notice`, `critical`, `alert` and `emergency` are shown as
  such instead of being folded into the four legacy levels.
- **The page keeps the newest 1,000 lines by default** (see `:limit` below).
  0.0.3 kept every line, so the browser DOM grew without limit.
- The backend is a native Erlang `:logger` handler instead of a
  `logger_backends` backend. Logs no longer travel through the endpoint's
  PubSub server.
- One handler per node is shared by all viewers. It collects lines while at
  least one Live Logs page is open and is switched off when the last one
  closes. 0.0.3 added one backend per viewer on every node and left an entry
  behind in the `logger_backends` supervisor for every page view.
- Lines are formatted on the node that logged them and sent to viewers in
  batches, about every 100 ms. Only the metadata keys requested through
  `:metadata` are sent. 0.0.3 broadcast each event with all of its metadata
  to the whole cluster and never displayed it.
- The page follows the newest line by itself, stops when you scroll up and
  shows a "Jump to latest" button. This replaces the Autoscroll checkbox.
- Timestamps are shown in the local time zone of the node that serves the
  dashboard, or in UTC if that node sets `config :logger, utc_log: true`.
  Hovering over a timestamp shows the full UTC date and time.
- The dashboard's "Update every" refresh control is hidden on this page,
  where it had no effect.
- `%LiveDashboardLogger.Log{}` is now private.
- The locked development dependencies were updated
  ([#4](https://github.com/alisinabh/live_dashboard_logger/pull/4), thanks to
  [Kevin Schweikert](https://github.com/kevinschweikert)).

### Removed

- The `logger_backends` dependency and the direct `phoenix_pubsub`
  dependency. An application that uses `logger_backends` itself and relied on
  this library to bring it in must add it to its own dependencies.
- The internal modules `LiveDashboardLogger.Backend` and
  `LiveDashboardLogger.PubSub`.

### Added

- Support for Phoenix Live Dashboard 0.9. The supported range is now 0.8.6
  and later, including the 0.9 series; 0.0.3 could not be installed together
  with 0.9.
- Page options, passed as `live_logs: {LiveDashboardLogger, options}`:
  - `:metadata` - Logger metadata keys to show on each line. Defaults to `[]`.
  - `:limit` - maximum number of lines kept on the page. Defaults to `1000`.
- Minimum-level filter and text filter. The text filter matches the message,
  metadata values and, when node names are shown, the node name.
- Pause and resume. Lines that arrive while paused are skipped and counted.
- A button to clear the page.
- The node name on each line when more than one node is being tailed.
- A status line with the number of lines, the number of nodes when there is
  more than one, and the number of dropped lines; and an empty state for when
  there is nothing to show.
- Overload protection. Under a flood of logs, lines are dropped and counted
  instead of queued without bound, both on the logging node and between the
  page and a browser that cannot keep up, and the page shows how many were
  dropped.
- Nodes that join the cluster after the page was opened are picked up within
  a few seconds
  ([#1](https://github.com/alisinabh/live_dashboard_logger/issues/1)).
- A test suite, GitHub Actions CI (a matrix over Elixir/OTP versions and Live
  Dashboard 0.8 and 0.9, plus a weekly run against the newest dependencies),
  Dependabot, and Hex releases driven by tags.
- `mix dev`, which runs a demo application at
  <http://localhost:4040/dashboard/live_logs>.

### Fixed

- A connected node that does not have the library is skipped. In 0.0.3 it
  made the page crash and reconnect in a loop.
- The page works under a strict Content-Security-Policy: its styles and
  script carry the dashboard's CSP nonces. In 0.0.3 the styles were blocked.

## v0.0.3 (2025-02-23)

### Added

- Wrap checkbox to toggle wrapping of long lines
  ([#3](https://github.com/alisinabh/live_dashboard_logger/pull/3)).

### Changed

- Autoscroll uses a JavaScript hook shipped with the library instead of one
  that is internal to Phoenix Live Dashboard. This requires adding
  `on_mount: [LiveDashboardLogger.Hooks]` to the `live_dashboard` route
  ([#3](https://github.com/alisinabh/live_dashboard_logger/pull/3)).
- The log container uses the available height of the window
  ([#3](https://github.com/alisinabh/live_dashboard_logger/pull/3)).

Thanks to [Kevin Schweikert](https://github.com/kevinschweikert) for all of
the changes in this release.

## v0.0.2 (2025-02-11)

### Fixed

- Closing one Live Logs page no longer removes the logger backends of the
  other open pages.
- Log lines are no longer rendered with extra leading whitespace.

### Added

- Screenshot in the documentation.

## v0.0.1 (2025-02-10)

Initial release.

### Added

- "Live Logs" page for Phoenix Live Dashboard that streams the application's
  logs in real time, built on a `logger_backends` backend and Phoenix PubSub.
- Logs from all nodes that are connected when the page is opened.
- Autoscroll checkbox.
