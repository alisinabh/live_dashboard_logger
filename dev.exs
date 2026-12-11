# A demo application for working on the Live Logs page.
#
#     mix dev
#
# starts it at http://localhost:4040/dashboard/live_logs with a process that
# keeps logging in the background.
#
# Environment variables:
#
#   * `CSP=1` - serve the dashboard with a strict, nonce based Content
#     Security Policy
#   * `PEER=1` - also start a node that does not have this library
#   * `CLUSTER=1` - also start a node that has this library and logs too
#
# The last two need a distributed node:
#
#     CLUSTER=1 elixir --sname demo -S mix dev

Application.put_env(:phoenix, :json_library, Jason)

Application.put_env(:live_dashboard_logger, DemoWeb.Endpoint,
  url: [host: "localhost"],
  secret_key_base: String.duplicate("a", 64),
  live_view: [signing_salt: "aaaaaaaa"],
  http: [ip: {127, 0, 0, 1}, port: 4040],
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: Demo.PubSub,
  server: true,
  debug_errors: true
)

defmodule DemoWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :fetch_session
    plug :protect_from_forgery

    if System.get_env("CSP") do
      plug :content_security_policy
    end
  end

  def content_security_policy(conn, _opts) do
    nonce = Base.encode16(:crypto.strong_rand_bytes(8))

    conn
    |> Plug.Conn.assign(:csp_nonce, nonce)
    |> Plug.Conn.put_resp_header(
      "content-security-policy",
      "default-src 'self'; script-src 'nonce-#{nonce}'; style-src 'nonce-#{nonce}'; " <>
        "img-src 'self' data:; font-src 'self' data:; connect-src 'self' ws:"
    )
  end

  scope "/" do
    pipe_through :browser

    live_dashboard "/dashboard",
      additional_pages: [live_logs: {LiveDashboardLogger, metadata: [:request_id]}],
      csp_nonce_assign_key: :csp_nonce
  end
end

defmodule DemoWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :live_dashboard_logger

  @session_options [store: :cookie, key: "_demo", signing_salt: "aaaaaaaa"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Session, @session_options
  plug DemoWeb.Router
end

{:module, _, noise_beam, _} =
  defmodule Demo.Noise do
    # Logs what a small web application would log, at an uneven pace.
    require Logger

    def child_spec(_opts), do: %{id: __MODULE__, start: {Task, :start_link, [&loop/0]}}

    # For a process started from another node. Logs of processes whose group
    # leader is on another node are left to that node, so it takes a local one.
    def loop_on_peer do
      Process.group_leader(self(), Process.whereis(:user))
      loop()
    end

    def loop do
      Process.sleep(Enum.random(100..900))

      case :rand.uniform(100) do
        n when n <= 62 ->
          request()

        n when n <= 74 ->
          Logger.debug("Oban job Demo.Workers.Digest finished in #{ms()}ms")

        n when n <= 80 ->
          Logger.notice("Node worker-#{Enum.random(1..4)}@10.0.1.7 joined the cluster")

        n when n <= 90 ->
          slow_query()

        n when n <= 98 ->
          crash()

        99 ->
          Logger.critical("Database connection pool exhausted, 50 requests are waiting")

        100 ->
          Logger.alert("Disk /var/lib/demo is 97% full")
      end

      loop()
    end

    defp request do
      id = Enum.random(1..500)
      {method, path, status} = Enum.random(routes(id))
      Logger.metadata(request_id: Base.url_encode64(:crypto.strong_rand_bytes(6)))

      Logger.info("#{method} #{path}")

      Logger.debug("""
      Processing with DemoWeb.UserController.#{action(method)}/2
        Parameters: %{"id" => "#{id}"}
        Pipelines: [:browser]\
      """)

      Logger.debug("""
      QUERY OK source="users" db=#{ms()}.#{Enum.random(0..9)}ms idle=#{ms()}.#{Enum.random(0..9)}ms
      SELECT u0."id", u0."email", u0."name" FROM "users" AS u0 WHERE (u0."id" = $1) [#{id}]\
      """)

      Logger.info("Sent #{status} in #{ms()}ms")
      Logger.metadata(request_id: nil)
    end

    defp routes(id) do
      [
        {"GET", "/users/#{id}", 200},
        {"GET", "/users/#{id}/edit", 200},
        {"PUT", "/users/#{id}", 302},
        {"GET", "/users/#{id}", 404}
      ]
    end

    defp action("PUT"), do: "update"
    defp action(_method), do: "show"

    defp slow_query do
      columns =
        Enum.map_join(~w(id email name role locale inserted_at updated_at), ", ", &~s(u0."#{&1}"))

      Logger.warning(
        "Slow query took #{Enum.random(500..2500)}ms: SELECT #{columns}, count(o1.\"id\") " <>
          "FROM \"users\" AS u0 LEFT OUTER JOIN \"orders\" AS o1 ON o1.\"user_id\" = u0.\"id\" " <>
          "WHERE (u0.\"inserted_at\" > $1) GROUP BY u0.\"id\" ORDER BY count(o1.\"id\") DESC LIMIT 50"
      )
    end

    defp crash do
      Logger.error("""
      GenServer Demo.Mailer terminating
      ** (RuntimeError) connection to smtp.example.com:587 refused
          (demo 0.1.0) lib/demo/mailer.ex:42: Demo.Mailer.deliver/1
          (demo 0.1.0) lib/demo/mailer.ex:18: Demo.Mailer.handle_cast/2
          (stdlib 7.0) gen_server.erl:2434: :gen_server.try_handle_cast/3
          (stdlib 7.0) gen_server.erl:2420: :gen_server.handle_msg/3
          (stdlib 7.0) proc_lib.erl:333: :proc_lib.init_p_do_apply/3
      Last message: {:"$gen_cast", {:deliver, #{Enum.random(1..99)}}}\
      """)
    end

    defp ms, do: Enum.random(1..40)
  end

start_peer = fn name ->
  if not Node.alive?() do
    raise "PEER and CLUSTER need a distributed node: elixir --sname demo -S mix dev"
  end

  {:ok, _pid, peer} = :peer.start(%{name: name})
  peer
end

if System.get_env("PEER") do
  IO.puts("Started #{start_peer.(:bare)}, which does not have the library")
end

if System.get_env("CLUSTER") do
  peer = start_peer.(:worker)
  :ok = :erpc.call(peer, :code, :add_paths, [:code.get_path()])
  {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:live_dashboard_logger])

  {:module, Demo.Noise} =
    :erpc.call(peer, :code, :load_binary, [Demo.Noise, ~c"dev.exs", noise_beam])

  Node.spawn(peer, Demo.Noise, :loop_on_peer, [])

  IO.puts("Started #{peer}, which has the library and logs too")
end

{:ok, _pid} =
  Supervisor.start_link(
    [{Phoenix.PubSub, name: Demo.PubSub}, DemoWeb.Endpoint, Demo.Noise],
    strategy: :one_for_one
  )

Process.sleep(:infinity)
