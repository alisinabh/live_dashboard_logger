defmodule LiveDashboardLogger.TestEndpoint do
  @moduledoc false

  use Phoenix.Endpoint, otp_app: :live_dashboard_logger

  @session_options [store: :cookie, key: "_live_dashboard_logger", signing_salt: "test salt"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Session, @session_options
  plug LiveDashboardLogger.TestRouter
end
