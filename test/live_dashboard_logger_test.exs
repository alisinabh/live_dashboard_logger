defmodule LiveDashboardLoggerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias LiveDashboardLogger.Log
  alias LiveDashboardLogger.Server

  require Logger

  @endpoint LiveDashboardLogger.TestEndpoint
  @path "/dashboard/live_logs"
  @time DateTime.to_unix(~U[2025-03-04 05:06:07.089123Z], :microsecond)

  setup do
    # Every page opened here subscribes to the real server. Only errors are
    # let through, so the debug lines Phoenix logs do not show up on the pages.
    level = Logger.level()
    Logger.configure(level: :error)
    on_exit(fn -> Logger.configure(level: level) end)

    {:ok, conn: build_conn()}
  end

  describe "init/1" do
    test "returns the defaults" do
      assert LiveDashboardLogger.init([]) == {:ok, %{metadata: [], limit: 1000}}
    end

    test "accepts :metadata and :limit" do
      assert LiveDashboardLogger.init(metadata: [:request_id], limit: 5) ==
               {:ok, %{metadata: [:request_id], limit: 5}}
    end

    test "rejects invalid options" do
      assert_raise ArgumentError,
                   ~r/:metadata .* must be a list of atoms, got: :request_id/,
                   fn ->
                     LiveDashboardLogger.init(metadata: :request_id)
                   end

      assert_raise ArgumentError, ~r/:metadata .* must be a list of atoms/, fn ->
        LiveDashboardLogger.init(metadata: ["request_id"])
      end

      for limit <- [0, -1, 1.5, "10", nil] do
        assert_raise ArgumentError, ~r/:limit .* must be a positive integer/, fn ->
          LiveDashboardLogger.init(limit: limit)
        end
      end

      assert_raise ArgumentError, ~r/unknown keys \[:levels\]/, fn ->
        LiveDashboardLogger.init(levels: [:error])
      end

      for opts <- [:oops, [:oops], %{limit: 5}] do
        assert_raise ArgumentError, ~r/expects a keyword list of options, got: /, fn ->
          LiveDashboardLogger.init(opts)
        end
      end
    end
  end

  describe "the page" do
    test "is listed in the menu", %{conn: conn} do
      {:ok, home, _html} = live(conn, "/dashboard/home")
      assert has_element?(home, ~s(#menu-bar a[href="/dashboard/live_logs"]), "Live Logs")
    end

    test "mounts without lines and without the refresh control", %{conn: conn} do
      {:ok, view, html} = live(conn, @path)

      assert has_element?(view, "#menu-bar .menu-item.active", "Live Logs")
      assert has_element?(view, ".ldl-empty", "Waiting for logs…")
      assert status(view) =~ "0 lines"
      assert html =~ "Updates automatically"
      refute html =~ "Update every"
    end

    test "works in a router that still lists LiveDashboardLogger.Hooks", %{conn: conn} do
      view = open(conn, "/legacy/live_logs")
      push_logs(view, [log("still works")])

      assert messages(view) == ["still works"]
    end

    test "puts the CSP nonces on its tags and uses no inline styles", %{conn: conn} do
      conn = conn |> Plug.Conn.assign(:csp_nonce, "the-nonce") |> get(@path)
      page = conn |> html_response(200) |> LazyHTML.from_document() |> LazyHTML.query("#main")
      hook = "LiveDashboardLogger.Follow"

      assert count(page, ~s(style[nonce="the-nonce"])) == 1
      assert count(page, ~s(script[nonce="the-nonce"][data-phx-runtime-hook="#{hook}"])) == 1
      assert count(page, ~s([phx-hook="#{hook}"])) == 1
      assert count(page, "style:not([nonce]), script:not([nonce]), [style]") == 0

      {:ok, view, _html} = live(conn)
      push_logs(view, [log("a line")])

      assert view |> render() |> LazyHTML.from_fragment() |> count("[style]") == 0
    end
  end

  describe "lines" do
    test "show their level, metadata and message", %{conn: conn} do
      view = open(conn, "/metadata/live_logs")

      push_logs(view, [
        log("first"),
        log("second\n  indented", level: :warning, metadata: [request_id: "req-1", user_id: "7"])
      ])

      assert messages(view) == ["first", "second\n  indented"]
      assert has_element?(view, ".ldl-line.ldl-info .ldl-level", "[info]")
      assert has_element?(view, ".ldl-line.ldl-warning .ldl-level", "[warning]")
      assert has_element?(view, ".ldl-line.ldl-warning .ldl-meta", "request_id=req-1")
      assert has_element?(view, ".ldl-line.ldl-warning .ldl-meta", "user_id=7")
      refute has_element?(view, ".ldl-line.ldl-info .ldl-meta")
      refute has_element?(view, ".ldl-empty")
      assert status(view) =~ "2 lines"
    end

    # A node sends the keys that every open page asked for.
    test "show only the metadata keys the page asked for", %{conn: conn} do
      view = open(conn)
      push_logs(view, [log("Sent 200", metadata: [request_id: "req-1"])])

      assert messages(view) == ["Sent 200"]
      refute has_element?(view, ".ldl-meta")

      filter(view, query: "req-1")
      assert messages(view) == []
    end

    test "escape their content", %{conn: conn} do
      view = open(conn, "/metadata/live_logs")
      push_logs(view, [log("<script>alert(1)</script>", metadata: [tag: "<b>"])])

      assert messages(view) == ["<script>alert(1)</script>"]
      assert render(view) =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert has_element?(view, ".ldl-meta", "tag=<b>")
    end

    test "show the local time and keep the full UTC time in the title", %{conn: conn} do
      view = open(conn)
      push_logs(view, [log("timed")])

      {_date, {hour, minute, second}} = :calendar.system_time_to_local_time(@time, :microsecond)
      local = Time.to_string(Time.new!(hour, minute, second, {89_000, 3}))

      assert view
             |> element(".ldl-time")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text() ==
               local

      assert has_element?(view, ~s(.ldl-time[title="2025-03-04T05:06:07.089123Z"]))
    end

    test "show the UTC time when Logger is configured with utc_log", %{conn: conn} do
      utc_log = Application.get_env(:logger, :utc_log)
      Application.put_env(:logger, :utc_log, true)
      on_exit(fn -> Application.put_env(:logger, :utc_log, utc_log) end)

      view = open(conn)
      push_logs(view, [log("timed")])

      assert has_element?(view, ".ldl-time", "05:06:07.089")
    end

    test "are limited to the :limit option", %{conn: conn} do
      view = open(conn, "/options/live_logs")

      push_logs(view, for(n <- 1..5, do: log("line #{n}")))
      assert messages(view) == ["line 3", "line 4", "line 5"]
      assert status(view) =~ "3 lines"

      push_logs(view, [log("line 6")])
      assert messages(view) == ["line 4", "line 5", "line 6"]

      # The buffer the filters work on is limited too.
      filter(view, query: "line")
      assert messages(view) == ["line 4", "line 5", "line 6"]
      assert status(view) =~ "3 lines"
    end

    test "show their node once a second node is subscribed", %{conn: conn} do
      view = open(conn)
      push_logs(view, [log("local line")])

      refute has_element?(view, ".ldl-node")
      refute status(view) =~ "nodes"

      # Stands in for the server of another node.
      server = spawn(fn -> Process.sleep(:infinity) end)
      send(view.pid, {LiveDashboardLogger, :subscribed, :other@host, server})
      push_logs(view, [log("remote line", node: :other@host)], node: :other@host)

      assert messages(view) == ["local line", "remote line"]
      assert has_element?(view, ".ldl-node", Atom.to_string(node()))
      assert has_element?(view, ".ldl-node", "other@host")
      assert eventually(fn -> status(view) =~ "2 nodes" end)

      # A node that goes away is forgotten, its lines stay labelled.
      Process.exit(server, :kill)

      assert eventually(fn -> not (status(view) =~ "nodes") end)
      assert has_element?(view, ".ldl-node", "other@host")
    end

    # The dashboard shares the socket with the page and assigns `:nodes` to it
    # whenever a node connects.
    test "survive the dashboard noticing a new node", %{conn: conn} do
      view = open(conn)
      server = spawn(fn -> Process.sleep(:infinity) end)
      send(view.pid, {LiveDashboardLogger, :subscribed, :other@host, server})
      send(view.pid, {:nodeup, :other@host, %{}})

      push_logs(view, [log("still here")])
      assert messages(view) == ["still here"]
      assert status(view) =~ "2 nodes"
    end

    test "are held back until the browser has applied a large batch", %{conn: conn} do
      view = open(conn)

      push_logs(view, for(n <- 1..50, do: log("line #{n}")), ack: false)
      assert_push_event(view, "ldl:ack", %{})
      assert length(messages(view)) == 50

      # More than the page keeps: the oldest of them are given up.
      push_logs(view, for(n <- 1..1001, do: log("later #{n}")), ack: false)
      assert length(messages(view)) == 50
      assert status(view) =~ "1 dropped"

      render_hook(view, "ack", %{})
      messages = messages(view)
      assert length(messages) == 1000
      assert List.first(messages) == "later 2"
      assert List.last(messages) == "later 1001"
    end

    test "count what was dropped under load", %{conn: conn} do
      view = open(conn)
      refute status(view) =~ "dropped"

      push_logs(view, [], dropped: 7)
      assert status(view) =~ "7 dropped"

      push_logs(view, [log("made it")], dropped: 3)
      assert status(view) =~ "10 dropped"
      assert status(view) =~ ~r/\b1 line\b/
    end
  end

  describe "controls" do
    test "the level filter applies to lines already shown and to new ones", %{conn: conn} do
      view = open(conn)

      push_logs(view, for(level <- [:debug, :info, :notice, :warning, :error], do: log(level)))
      assert messages(view) == ~w(debug info notice warning error)

      filter(view, level: "warning")
      assert messages(view) == ~w(warning error)
      assert status(view) =~ "2 lines"

      push_logs(view, [log(:info), log(:critical)])
      assert messages(view) == ~w(warning error critical)

      filter(view, level: "error")
      push_logs(view, [log(:alert), log(:emergency), log(:warning)])
      assert messages(view) == ~w(error critical alert emergency)

      filter(view, level: "debug")
      assert length(messages(view)) == 10
    end

    test "the text filter applies to lines already shown and to new ones", %{conn: conn} do
      view = open(conn, "/metadata/live_logs")

      push_logs(view, [
        log("GET /users"),
        log("Sent 200", metadata: [request_id: "ReqAbc"]),
        log("from far away", node: :elsewhere@host)
      ])

      filter(view, query: "get /USERS")
      assert messages(view) == ["GET /users"]

      filter(view, query: "reqabc")
      assert messages(view) == ["Sent 200"]

      # Node names are not on the page yet, so they do not count.
      filter(view, query: "ELSEWHERE@")
      assert messages(view) == []

      server = spawn(fn -> Process.sleep(:infinity) end)
      send(view.pid, {LiveDashboardLogger, :subscribed, :elsewhere@host, server})
      assert messages(view) == ["from far away"]

      push_logs(view, [log("from here"), log("also far", node: :elsewhere@host)])
      assert messages(view) == ["from far away", "also far"]

      filter(view, query: "")
      assert length(messages(view)) == 5
    end

    test "a filter keeps the lines on the page that still match", %{conn: conn} do
      # This page keeps 3 lines.
      view = open(conn, "/options/live_logs")
      noise = for n <- 1..3, do: log("noise #{n}")
      filter(view, level: "error")

      push_logs(view, [log("boom one", level: :error) | noise])
      push_logs(view, [log("boom two", level: :error) | noise])
      assert messages(view) == ["boom one", "boom two"]

      filter(view, level: "error", query: "BOOM")
      assert messages(view) == ["boom one", "boom two"]

      filter(view, level: "error", query: "two")
      assert messages(view) == ["boom two"]
    end

    test "both filters work together and say so when they hide everything", %{conn: conn} do
      view = open(conn)
      push_logs(view, [log("checkout failed", level: :error), log("checkout ok")])

      filter(view, level: "error", query: "checkout")
      assert messages(view) == ["checkout failed"]

      filter(view, level: "error", query: "ok")
      assert messages(view) == []
      assert has_element?(view, ".ldl-empty", "No lines match the filters.")
      assert status(view) =~ "0 lines"
    end

    test "wrap can be switched off and on", %{conn: conn} do
      view = open(conn)
      assert has_element?(view, "#ldl-box.ldl-wrap")

      view |> element(".ldl-check input") |> render_click()
      refute has_element?(view, "#ldl-box.ldl-wrap")

      view |> element(".ldl-check input") |> render_click()
      assert has_element?(view, "#ldl-box.ldl-wrap")
    end

    test "pause discards and counts lines until resumed", %{conn: conn} do
      view = open(conn)
      push_logs(view, [log("before")])
      refute status(view) =~ "Paused"

      view |> element("button", "Pause") |> render_click()
      assert status(view) =~ "Paused, 0 skipped"

      push_logs(view, [log("skipped 1"), log("skipped 2")])
      push_logs(view, [log("skipped 3")])
      assert messages(view) == ["before"]
      assert status(view) =~ "Paused, 3 skipped"

      view |> element("button", "Resume") |> render_click()
      assert has_element?(view, "button", "Pause")
      refute status(view) =~ "Paused"

      push_logs(view, [log("after")])
      assert messages(view) == ["before", "after"]

      # Skipped lines are gone for good.
      filter(view, query: "e")
      assert messages(view) == ["before", "after"]
    end

    test "clear empties the page and resets the counters", %{conn: conn} do
      view = open(conn)
      push_logs(view, [log("one"), log("two")], dropped: 4)

      view |> element("button", "Clear") |> render_click()
      assert messages(view) == []
      assert has_element?(view, ".ldl-empty", "Waiting for logs…")
      assert status(view) =~ "0 lines"
      refute status(view) =~ "dropped"

      # Nothing is left behind for the filters to bring back.
      filter(view, level: "info")
      assert messages(view) == []

      push_logs(view, [log("three")])
      assert messages(view) == ["three"]
    end
  end

  describe "with the real logger" do
    test "nothing is collected before a page connects", %{conn: conn} do
      assert eventually(fn -> not collecting?() end)

      assert conn |> get(@path) |> html_response(200) =~ "Waiting for logs…"
      refute collecting?()
    end

    @tag :capture_log
    test "log lines show up and collecting stops when the page goes away", %{conn: conn} do
      view = open(conn, "/options/live_logs")
      assert eventually(&collecting?/0)

      # At this level LiveView logs each event from the page's process.
      # Showing those would make every displayed line produce another one.
      Logger.configure(level: :debug)
      view |> element("input[phx-click=toggle_wrap]") |> render_click()

      Logger.error("something broke", request_id: "req-42", secret: "not asked for")

      assert eventually(fn -> messages(view) == ["something broke"] end)
      assert has_element?(view, ".ldl-line.ldl-error .ldl-meta", "request_id=req-42")
      refute render(view) =~ "not asked for"

      GenServer.stop(view.pid)
      assert eventually(fn -> not collecting?() end)
    end
  end

  defp open(conn, path \\ @path) do
    {:ok, view, _html} = live(conn, path)
    view
  end

  defp log(message, fields \\ [])

  defp log(level, fields) when is_atom(level) do
    log(Atom.to_string(level), [level: level] ++ fields)
  end

  defp log(message, fields) do
    struct!(%Log{level: :info, message: message, time: @time, node: node()}, fields)
  end

  # Sends a batch the way the server does, waits until it is rendered and
  # answers as the browser would if it was asked to confirm.
  defp push_logs(view, logs, opts \\ []) do
    node = Keyword.get(opts, :node, node())
    send(view.pid, {LiveDashboardLogger, :logs, node, logs, Keyword.get(opts, :dropped, 0)})
    render(view)
    if Keyword.get(opts, :ack, true), do: render_hook(view, "ack", %{})
  end

  defp filter(view, fields) do
    view |> form("#ldl-filters", Map.new(fields)) |> render_change()
  end

  defp messages(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".ldl-message")
    |> Enum.map(&LazyHTML.text/1)
  end

  defp status(view) do
    view |> element(".ldl-status") |> render()
  end

  defp count(html, selector) do
    html |> LazyHTML.query(selector) |> Enum.count()
  end

  # The server either removes its handler or switches it off when nobody is
  # watching. Both mean that log events are no longer collected.
  defp collecting? do
    case :logger.get_handler_config(Server.handler_id()) do
      {:ok, %{level: level}} -> level != :none
      {:error, _reason} -> false
    end
  end

  defp eventually(fun, attempts \\ 200) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, attempts - 1)
    end
  end
end
