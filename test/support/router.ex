defmodule LiveDashboardLogger.TestRouter do
  @moduledoc false

  use Phoenix.Router

  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :fetch_session
  end

  scope "/" do
    pipe_through :browser

    live_dashboard "/dashboard",
      additional_pages: [live_logs: LiveDashboardLogger],
      csp_nonce_assign_key: :csp_nonce

    live_dashboard "/metadata",
      live_session_name: :live_dashboard_metadata,
      additional_pages: [
        live_logs: {LiveDashboardLogger, metadata: [:request_id, :user_id, :tag]}
      ]

    live_dashboard "/options",
      live_session_name: :live_dashboard_options,
      additional_pages: [
        live_logs: {LiveDashboardLogger, metadata: [:request_id, :user_id], limit: 3}
      ]

    # How routers were set up for versions before 0.1.0.
    live_dashboard "/legacy",
      live_session_name: :live_dashboard_legacy,
      additional_pages: [live_logs: LiveDashboardLogger],
      on_mount: [LiveDashboardLogger.Hooks]
  end
end
