defmodule LiveDashboardLogger.BackendCase do
  @moduledoc false

  # Shared helpers for the backend tests (server, handler, cluster).
  #
  # The test files load it with `Code.require_file/2`, so it does not depend
  # on `test/support` or on anything in `test_helper.exs` besides
  # `ExUnit.start/0`.

  use ExUnit.CaseTemplate

  import ExUnit.Assertions

  alias LiveDashboardLogger.Server

  using do
    quote do
      import LiveDashboardLogger.BackendCase

      alias LiveDashboardLogger.Handler
      alias LiveDashboardLogger.Log
      alias LiveDashboardLogger.Server

      require Logger
    end
  end

  # Console output is silenced by turning the default handler off for the
  # module, not with `capture_log`, for two reasons. The handler ExUnit
  # installs for it raises in the logging process on an event that can not be
  # formatted, and these tests log such events on purpose. And ExUnit adds and
  # removes handlers around every test, while these tests look at the handlers
  # of `:logger` (see also "other users of :logger" in `server_test.exs`).
  setup_all do
    {:ok, _} = Application.ensure_all_started(:live_dashboard_logger)

    with {:ok, %{level: level}} <- :logger.get_handler_config(:default) do
      :ok = :logger.set_handler_config(:default, :level, :none)
      on_exit(fn -> :logger.set_handler_config(:default, :level, level) end)
    end

    :ok
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:live_dashboard_logger)
    await_idle_server()

    # The tests assume every level reaches the handlers unless they say
    # otherwise.
    level = Logger.level()
    Logger.configure(level: :debug)

    on_exit(fn ->
      # The subscribers of the test are gone by now: let the server finish
      # with the logger before anything else touches it.
      settle()
      Logger.configure(level: level)
    end)

    :ok
  end

  @doc """
  Waits until the server on `node` has no subscribers and its handler is not
  active, which is the state every test starts from.
  """
  def await_idle_server(node \\ node(), timeout \\ 5_000) do
    unless settle(node, timeout) do
      flunk(
        "the server on #{inspect(node)} is not idle (no subscribers, handler not active). " <>
          "Handler: #{inspect(handler_config(node))}. " <>
          "State (nil when it does not answer): #{inspect(server_state(node))}"
      )
    end

    :ok
  end

  @doc "Like `await_idle_server/2`, but returns whether the server became idle."
  def settle(node \\ node(), timeout \\ 5_000) do
    deadline = now() + timeout
    do_settle(node, deadline)
  end

  defp do_settle(node, deadline) do
    cond do
      idle?(node) ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(10)
        do_settle(node, deadline)
    end
  end

  defp idle?(node) do
    match?(%{subscribers: subscribers} when subscribers == %{}, server_state(node)) and
      not handler_active?(node)
  end

  @doc "The state of the server on `node`, or `nil` when it is not running."
  def server_state(node \\ node()) do
    :sys.get_state({Server, node}, 5_000)
  catch
    :exit, _ -> nil
  end

  def server_pid(node \\ node()) do
    if node == node() do
      Process.whereis(Server)
    else
      :erpc.call(node, Process, :whereis, [Server], 5_000)
    end
  end

  def handler_ids(node \\ node()) do
    if node == node() do
      :logger.get_handler_ids()
    else
      :erpc.call(node, :logger, :get_handler_ids, [], 5_000)
    end
  end

  @doc "The configuration of the handler in `:logger`, or `nil` when there is none."
  def handler_config(node \\ node()) do
    result =
      if node == node() do
        :logger.get_handler_config(Server.handler_id())
      else
        :erpc.call(node, :logger, :get_handler_config, [Server.handler_id()], 5_000)
      end

    case result do
      {:ok, config} -> config
      {:error, _} -> nil
    end
  end

  @doc """
  Whether `:logger` passes events to the handler on `node`: it is there and
  its level lets something through.
  """
  def handler_active?(node \\ node()) do
    case handler_config(node) do
      nil -> false
      %{level: :none} -> false
      %{} -> true
    end
  end

  @doc "Subscribes the calling process and waits for the acknowledgement."
  def subscribe!(node \\ node(), opts \\ []) do
    :ok = Server.subscribe(node, opts)
    assert_receive {LiveDashboardLogger, :subscribed, ^node, pid}, 5_000
    pid
  end

  @doc "A text that identifies the log lines of one test."
  def marker do
    "ldl-#{System.unique_integer([:positive])}-"
  end

  def marked?(%{message: message}, marker) when is_binary(message) do
    String.contains?(message, marker)
  end

  def marked?(_log, _marker), do: false

  @doc """
  Receives batches until `count` lines whose message contains `marker` have
  arrived and returns those lines in the order they arrived.
  """
  def collect(marker, count \\ 1, timeout \\ 5_000) do
    deadline = now() + timeout
    do_collect(marker, count, deadline, [])
  end

  defp do_collect(_marker, count, _deadline, acc) when length(acc) >= count, do: acc

  defp do_collect(marker, count, deadline, acc) do
    receive do
      {LiveDashboardLogger, :logs, _node, logs, _dropped} ->
        do_collect(marker, count, deadline, acc ++ Enum.filter(logs, &marked?(&1, marker)))
    after
      max(deadline - now(), 0) ->
        flunk(
          "expected #{count} log line(s) containing #{inspect(marker)}, " <>
            "got #{length(acc)}: #{inspect(acc)}"
        )
    end
  end

  @doc "Like `collect/3` for a single line."
  def collect_one(marker, timeout \\ 5_000) do
    [log] = collect(marker, 1, timeout)
    log
  end

  @doc """
  Receives batches until a line containing `sentinel` arrives and returns
  every line received up to and including that batch.

  It is how the tests show that a line was *not* delivered without sleeping:
  log the line, log a sentinel after it, and look at what came before.
  """
  def collect_until(sentinel, timeout \\ 5_000) do
    deadline = now() + timeout
    do_collect_until(sentinel, deadline, [])
  end

  defp do_collect_until(sentinel, deadline, acc) do
    receive do
      {LiveDashboardLogger, :logs, _node, logs, _dropped} ->
        acc = acc ++ logs

        if Enum.any?(logs, &marked?(&1, sentinel)) do
          acc
        else
          do_collect_until(sentinel, deadline, acc)
        end
    after
      max(deadline - now(), 0) ->
        flunk("the sentinel line #{inspect(sentinel)} did not arrive, got: #{inspect(acc)}")
    end
  end

  @doc """
  Receives batches until the lines and the dropped counts add up to `total`
  (or the timeout passes) and returns `{batches, received, dropped}`.
  """
  def collect_total(total, timeout \\ 15_000) do
    deadline = now() + timeout
    do_collect_total(total, deadline, [], 0, 0)
  end

  defp do_collect_total(total, _deadline, batches, received, dropped)
       when received + dropped >= total do
    {Enum.reverse(batches), received, dropped}
  end

  defp do_collect_total(total, deadline, batches, received, dropped) do
    receive do
      {LiveDashboardLogger, :logs, _node, logs, batch_dropped} ->
        do_collect_total(
          total,
          deadline,
          [{logs, batch_dropped} | batches],
          received + length(logs),
          dropped + batch_dropped
        )
    after
      max(deadline - now(), 0) -> {Enum.reverse(batches), received, dropped}
    end
  end

  @doc """
  Starts a process that subscribes to `node` and forwards everything it
  receives to the caller as `{:forwarded, subscriber_pid, message}`.

  It stops when it receives `:stop`, and with the test.
  """
  def start_subscriber(node \\ node(), opts \\ []) do
    parent = self()

    pid =
      spawn_link(fn ->
        Server.subscribe(node, opts)
        forward_loop(parent)
      end)

    assert_receive {:forwarded, ^pid, {LiveDashboardLogger, :subscribed, ^node, _server}}, 5_000
    pid
  end

  defp forward_loop(parent) do
    receive do
      :stop ->
        :ok

      {:run, fun} ->
        fun.()
        forward_loop(parent)

      message ->
        send(parent, {:forwarded, self(), message})
        forward_loop(parent)
    end
  end

  @doc "Stops a process started with `start_subscriber/2` and waits for it."
  def stop_subscriber(pid, reason \\ :stop) do
    ref = Process.monitor(pid)

    case reason do
      :stop ->
        send(pid, :stop)

      :kill ->
        Process.unlink(pid)
        Process.exit(pid, :kill)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    :ok
  end

  @doc "Like `collect/3`, for the batches forwarded by a `start_subscriber/2` process."
  def collect_forwarded(pid, marker, count \\ 1, timeout \\ 5_000) do
    deadline = now() + timeout
    do_collect_forwarded(pid, marker, count, deadline, [])
  end

  defp do_collect_forwarded(_pid, _marker, count, _deadline, acc) when length(acc) >= count do
    acc
  end

  defp do_collect_forwarded(pid, marker, count, deadline, acc) do
    receive do
      {:forwarded, ^pid, {LiveDashboardLogger, :logs, _node, logs, _dropped}} ->
        acc = acc ++ Enum.filter(logs, &marked?(&1, marker))
        do_collect_forwarded(pid, marker, count, deadline, acc)
    after
      max(deadline - now(), 0) ->
        flunk(
          "expected #{count} forwarded log line(s) containing #{inspect(marker)}, " <>
            "got #{length(acc)}: #{inspect(acc)}"
        )
    end
  end

  @doc """
  Runs `fun` while the process `pid` does not handle its messages, and returns
  the result. The process always resumes, also when `fun` fails.
  """
  def while_suspended(pid, fun) do
    :ok = :sys.suspend(pid)

    try do
      fun.()
    after
      :sys.resume(pid)
    end
  end

  @doc "Polls `fun` until it returns a truthy value."
  def eventually(fun, timeout \\ 5_000, message \\ "the condition did not become true") do
    deadline = now() + timeout
    do_eventually(fun, deadline, message)
  end

  defp do_eventually(fun, deadline, message) do
    cond do
      result = fun.() ->
        result

      now() >= deadline ->
        flunk(message)

      true ->
        Process.sleep(10)
        do_eventually(fun, deadline, message)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
