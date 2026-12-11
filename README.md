# LiveDashboard Logger

[![Hex.pm](https://img.shields.io/hexpm/v/live_dashboard_logger.svg)](https://hex.pm/packages/live_dashboard_logger)
[![Hex Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/live_dashboard_logger)
[![CI](https://github.com/alisinabh/live_dashboard_logger/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/alisinabh/live_dashboard_logger/actions/workflows/ci.yml?query=branch%3Amain)

A "Live Logs" page for [Phoenix Live Dashboard](https://github.com/phoenixframework/phoenix_live_dashboard)
that tails your application's logs in the browser as they are written, from
every node of the cluster. Setup is one line in the router. Log lines are
collected only while somebody has the page open.

![The Live Logs page in Phoenix Live Dashboard](https://raw.githubusercontent.com/alisinabh/live_dashboard_logger/main/assets/live-logger-dashboard-screenshot.png)

It is a tail, not a log store: the page shows lines logged while it is open
and keeps nothing afterwards.

## Features

- Tails every connected node that has the library. Nodes that join later are
  picked up within a few seconds.
- Minimum-level filter and text filter.
- Pause and resume, clear, and a wrap toggle for long lines.
- Follows the newest line. Scrolling up stops following; "Jump to latest"
  resumes it.
- Shows the Logger metadata keys you choose, such as `request_id`, on each line.
- Bounded under load: a flood of logs is dropped and counted instead of
  queued, on the logging node and on the way to the browser, and the page
  reports how many lines were dropped.
- Works under a strict Content-Security-Policy.
- Nothing to set up outside the router: no application config, no PubSub
  server and no entry in your supervision tree.

## Requirements

- Elixir 1.15 or later
- Phoenix 1.8 or later
- Phoenix LiveView 1.1 or later
- Phoenix Live Dashboard 0.8.6 or later, including the 0.9 series

## Installation

Add the dependency to `mix.exs`:

```elixir
def deps do
  [
    {:live_dashboard_logger, "~> 0.1.0"}
  ]
end
```

Then add the page to your `live_dashboard` route:

```elixir
# lib/my_app_web/router.ex
live_dashboard "/dashboard",
  additional_pages: [live_logs: LiveDashboardLogger]
```

Run `mix deps.get`, restart the application and open "Live Logs" in the
dashboard menu. The key (`live_logs` here) is the page's path:
`/dashboard/live_logs`.

## Options

Options are given as a `{module, options}` tuple:

```elixir
live_dashboard "/dashboard",
  additional_pages: [
    live_logs: {LiveDashboardLogger, metadata: [:request_id], limit: 2000}
  ]
```

- `:metadata` - a list of [Logger metadata](https://hexdocs.pm/logger/Logger.html#module-metadata)
  keys to show on each line, as `key=value`. Defaults to `[]`. A key that an
  event does not have is left out of that line.
- `:limit` - the maximum number of lines kept on the page. When it is reached,
  the oldest lines are removed. Defaults to `1000`. Each open page also holds
  up to this many lines in its server process, so that a changed filter can be
  applied to lines that were already received.

An unknown option or an invalid value raises an `ArgumentError` when the
dashboard is loaded.

The page receives the events that pass your application's Logger level. With
`config :logger, level: :info`, debug messages are discarded before they reach
any handler, including this one. The settings of other handlers, such as the
level or format of the console handler, do not affect the page.

## The page

Each line shows the time, the level, the node name (when more than one node is
being tailed), the selected metadata and the message.

- **Time** is the time of day with milliseconds, in the local time zone of the
  node that serves the dashboard, or in UTC if that node sets
  `config :logger, utc_log: true`. Hovering over it shows the full UTC
  timestamp.
- **Level** selects the minimum level to show, from `debug` (everything) to
  `error`.
- **Filter** keeps the lines that contain the text, ignoring case, in the
  message, a metadata value or, when node names are shown, the node name.
- **Wrap** toggles wrapping of long lines. It is on by default.
- **Pause** stops adding lines. Lines that arrive while paused are not kept;
  the status line counts them as skipped. **Resume** continues with new lines.
- **Clear** empties the page and resets the counters.
- The view follows the newest line. Scrolling up stops following and shows a
  **Jump to latest** button; the button, or scrolling back to the bottom,
  resumes it.
- The status line under the log shows the number of lines on the page, the
  number of nodes when there is more than one, and the number of lines dropped
  under load, if any.

Level and Filter also apply to the lines that are on the page and to the
newest `:limit` lines that were received, including those a filter was hiding.

What the page itself does is not shown: Phoenix logs each LiveView event, and
the events of a Live Logs page are left out of that page's lines.

## How it works

Every node that has the library runs one small server process. It is started
by the library's own application, so there is nothing to add to your
supervision tree. While no Live Logs page is open, the server is idle and no
log line is formatted or sent anywhere.

When a page is opened, it subscribes to the server on each connected node. The
first subscriber makes the server install an Erlang `:logger` handler on that
node; later viewers share the same handler. The handler formats each message
on the node that logged it, picks the metadata keys that viewers asked for,
and hands the line to the server. The server sends the collected lines to the
viewers in batches, about every 100 ms. When the last viewer goes away (the
page is closed, or its connection is lost), the handler is switched off. It
stays registered with `:logger` at level `:none`, which costs one lookup per
log event, because removing and re-adding handlers is not safe while other
code changes the handler list at the same time.

Lines are never queued without bound. If the server has fallen behind, or has
already collected a full batch (1,000 lines) for the current interval, new
lines are counted and dropped. The count travels with the next batch, and the
page shows how many lines were dropped.

The page does not send lines to the browser faster than the browser applies
them. After a large batch it waits for the browser to confirm before sending
more; lines that arrive meanwhile wait in the page's server process, and once
more than `:limit` (at least 1,000) are waiting, the oldest are dropped and
counted too. In the browser, only the newest `:limit` lines are kept.

## Multi-node

- Add the library to every application in the cluster whose logs you want to
  see. A connected node that does not have it is skipped; the page keeps
  working with the other nodes.
- The library does not connect nodes. It uses the nodes that are already
  connected through Distributed Erlang and looks for new ones every few
  seconds.
- Only formatted lines and the requested metadata keys are sent between nodes,
  in batches. Metadata values are converted to text on the node that logged
  them, and long values are truncated.
- An event logged by a process whose group leader is on another node, such
  as code run through `:erpc` or from a remote shell, is shown under the node
  of that group leader, not the node where the code ran. Erlang's `:logger`
  forwards such events there, and the console output does the same.

## Security

Logs often contain personal data, tokens and other secrets, and this page
shows them to anyone who can open the dashboard. In production, put the
dashboard behind authentication, as described in the Live Dashboard
documentation under
[Add dashboard access on all environments (including production)](https://hexdocs.pm/phoenix_live_dashboard/Phoenix.LiveDashboard.html#module-extra-add-dashboard-access-on-all-environments-including-production).
Only list metadata keys in `:metadata` that every dashboard user may see.

If your application sends a Content-Security-Policy header, pass
`:csp_nonce_assign_key` to `live_dashboard` as you would for the dashboard
itself (see its
[options](https://hexdocs.pm/phoenix_live_dashboard/Phoenix.LiveDashboard.Router.html#live_dashboard/2-options)).
The page's `<style>` and `<script>` tags carry those nonces, and it uses no
inline `style` attributes.

## Upgrading from 0.0.x

1. Check the requirements above. 0.1.0 needs Phoenix 1.8 and Phoenix
   LiveView 1.1 or later; 0.0.3 also accepted Phoenix 1.7 and LiveView 1.0.
2. Change the dependency to `{:live_dashboard_logger, "~> 0.1.0"}`.
3. Remove `on_mount: [LiveDashboardLogger.Hooks]` from the `live_dashboard`
   route. It is no longer needed. The module is still there as a deprecated
   no-op, so a router that keeps the line continues to work, but it will be
   removed in a later release.

Things that behave differently:

- Level names are the real Logger levels. `[warn]` is now `[warning]`, and
  `notice`, `critical`, `alert` and `emergency` are shown as such.
- The page keeps the newest 1,000 lines by default instead of growing without
  limit. Raise `:limit` if you need more scrollback.
- The Autoscroll checkbox is gone. The page follows the newest line until you
  scroll up.
- The library no longer depends on `logger_backends` or directly on
  `phoenix_pubsub`. If your application uses `logger_backends` itself and
  relied on this library to bring it in, add it to your own dependencies.
- `LiveDashboardLogger.Backend` and `LiveDashboardLogger.PubSub` are gone, and
  the `%LiveDashboardLogger.Log{}` struct is private. None of them was meant
  to be used directly.
- During a rolling deploy, expect a Live Logs page served by a node that
  still runs 0.0.x to fail while a 0.1.0 node is connected. Pages served by
  0.1.0 nodes skip the nodes that are still on 0.0.x.

The full list of changes is in the [changelog](CHANGELOG.md).

## Development

```console
$ mix deps.get
$ mix test
$ mix dev
```

`mix dev` starts a demo application that keeps logging, with the dashboard at
<http://localhost:4040/dashboard/live_logs>. The comments at the top of
`dev.exs` list switches for running it with a strict Content-Security-Policy
or with a second node.

## Contributing

Bug reports and pull requests are welcome on
[GitHub](https://github.com/alisinabh/live_dashboard_logger). Please run
`mix format` and `mix test` before opening a pull request.

## License

MIT. See [LICENSE.md](LICENSE.md).
