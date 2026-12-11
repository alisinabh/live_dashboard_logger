defmodule LiveDashboardLogger.Hooks do
  @moduledoc """
  No longer needed.

  Up to version 0.0.3 this module had to be listed in the `:on_mount` option
  of `live_dashboard` to load the JavaScript of the Live Logs page. Since
  0.1.0 the page loads it by itself, so this hook does nothing. It is only
  kept so routers that still list it keep compiling, and it will be removed
  in a later release.

  You can safely delete it from your router:

      live_dashboard "/dashboard",
        additional_pages: [live_logs: LiveDashboardLogger],
        # remove this option
        on_mount: [LiveDashboardLogger.Hooks]
  """

  @doc false
  def on_mount(_arg, _params, _session, socket), do: {:cont, socket}
end
