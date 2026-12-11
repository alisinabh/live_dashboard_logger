Application.put_env(:phoenix, :json_library, Jason)

Application.put_env(:live_dashboard_logger, LiveDashboardLogger.TestEndpoint,
  url: [host: "localhost"],
  secret_key_base: String.duplicate("a", 64),
  live_view: [signing_salt: "test salt"],
  server: false
)

{:ok, _pid} = LiveDashboardLogger.TestEndpoint.start_link()

ExUnit.start()
