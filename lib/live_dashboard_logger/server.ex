defmodule LiveDashboardLogger.Server do
  @moduledoc false

  # One server runs on every node that has this library.
  #
  # It installs the `:logger` handler when the first page starts watching and
  # switches it off while nobody is. Log lines arrive from the handler, are
  # collected into batches and sent to every subscriber, which can live on any
  # node of the cluster.
  #
  # Subscribers receive:
  #
  #   * `{LiveDashboardLogger, :subscribed, node, server_pid}` after each
  #     `subscribe/2`
  #   * `{LiveDashboardLogger, :logs, node, logs, dropped}` where `logs` is a
  #     list of `LiveDashboardLogger.Log` in the order they were logged and
  #     `dropped` counts the lines discarded under load since the last batch

  use GenServer

  alias LiveDashboardLogger.Handler

  @handler_id :live_dashboard_logger
  @flush_interval 100
  @max_batch 1_000
  @max_queue 2_000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Subscribes the calling process to the logs of `node`.

  It never blocks or fails: a node without this library ignores the request.
  The server answers with a `:subscribed` message. Calling it again replaces
  the options of the existing subscription.

  ## Options

    * `:metadata` - metadata keys to include in each log line
    * `:exclude_self` - when `true`, lines logged by the calling process
      itself are not collected. A page needs this: LiveView logs each of its
      events, so showing a line would otherwise produce another one.
  """
  def subscribe(node, opts \\ []) do
    GenServer.cast({__MODULE__, node}, {:subscribe, self(), opts})
  end

  def unsubscribe(node) do
    GenServer.cast({__MODULE__, node}, {:unsubscribe, self()})
  end

  @doc false
  def handler_id, do: @handler_id

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    # A previous server may have died without removing its handler.
    _ = :logger.remove_handler(@handler_id)

    {:ok,
     %{
       subscribers: %{},
       installed?: false,
       buffer: [],
       buffered: 0,
       dropped: 0,
       timer: nil,
       counter: :atomics.new(1, signed: false)
     }}
  end

  @impl true
  def handle_cast({:subscribe, pid, opts}, state) when is_pid(pid) do
    metadata = metadata_keys(opts)

    ref =
      case state.subscribers do
        %{^pid => %{ref: ref}} -> ref
        _ -> Process.monitor(pid)
      end

    subscriber = %{ref: ref, metadata: metadata, exclude_self?: exclude_self?(opts)}
    subscribers = Map.put(state.subscribers, pid, subscriber)
    state = sync_handler(%{state | subscribers: subscribers})
    send(pid, {LiveDashboardLogger, :subscribed, node(), self()})

    {:noreply, state}
  end

  def handle_cast({:unsubscribe, pid}, state) do
    {:noreply, remove_subscriber(state, pid)}
  end

  # Requests come from any node, possibly running another version of this
  # library. One that is not understood must not take the server down.
  def handle_cast(_request, state) do
    {:noreply, state}
  end

  @impl true
  def handle_call(_request, _from, state) do
    {:reply, {:error, :unknown_request}, state}
  end

  @impl true
  def handle_info({:log, _log}, %{buffered: buffered} = state) when buffered >= @max_batch do
    {:noreply, %{state | dropped: state.dropped + 1}}
  end

  def handle_info({:log, log}, state) do
    state = %{state | buffer: [log | state.buffer], buffered: state.buffered + 1}
    {:noreply, schedule_flush(state)}
  end

  def handle_info(:flush, state) do
    dropped = state.dropped + :atomics.exchange(state.counter, 1, 0)

    if state.buffer != [] or dropped > 0 do
      message = {LiveDashboardLogger, :logs, node(), Enum.reverse(state.buffer), dropped}
      # Without :noconnect, a subscriber on a node that just went away would
      # make the server wait for a new connection to it.
      Enum.each(state.subscribers, fn {pid, _} -> :erlang.send(pid, message, [:noconnect]) end)
    end

    {:noreply, %{state | buffer: [], buffered: 0, dropped: 0, timer: nil}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, remove_subscriber(state, pid)}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, _state) do
    _ = :logger.remove_handler(@handler_id)
    :ok
  end

  defp metadata_keys(opts) do
    for key <- List.wrap(opts[:metadata]), is_atom(key), do: key
  rescue
    _ -> []
  end

  defp exclude_self?(opts) do
    is_list(opts) and Keyword.get(opts, :exclude_self) == true
  rescue
    _ -> false
  end

  defp remove_subscriber(state, pid) do
    case Map.pop(state.subscribers, pid) do
      {%{ref: ref}, subscribers} ->
        Process.demonitor(ref, [:flush])
        sync_handler(%{state | subscribers: subscribers})

      {nil, _} ->
        state
    end
  end

  defp schedule_flush(%{timer: nil} = state) do
    %{state | timer: Process.send_after(self(), :flush, @flush_interval)}
  end

  defp schedule_flush(state), do: state

  # Installs or updates the handler so it matches the subscribers.
  #
  # Once installed, the handler stays until the server stops. With no
  # subscribers it is switched off through its level, which costs a lookup per
  # log event and nothing else. It is not removed and added again each time,
  # because `:logger.remove_handler/1` is not safe while anything else adds or
  # removes a handler: the two calls overwrite each other's list of handlers.
  defp sync_handler(%{subscribers: subscribers} = state) when map_size(subscribers) == 0 do
    if state.installed?, do: :logger.update_handler_config(@handler_id, :level, :none)
    :atomics.put(state.counter, 1, 0)
    %{state | buffer: [], buffered: 0, dropped: 0}
  end

  defp sync_handler(state) do
    metadata =
      state.subscribers
      |> Enum.flat_map(fn {_pid, %{metadata: metadata}} -> metadata end)
      |> Enum.uniq()

    config = %{
      server: self(),
      excluded:
        for({pid, %{exclude_self?: true}} <- state.subscribers, into: %{}, do: {pid, true}),
      metadata: metadata,
      counter: state.counter,
      max_queue: @max_queue,
      formatter: Logger.Formatter.new(format: "$message", colors: [enabled: false])
    }

    :ok =
      with true <- state.installed?,
           :ok <- :logger.update_handler_config(@handler_id, %{level: :all, config: config}) do
        :ok
      else
        # Not installed yet, or something else removed our handler.
        _ -> add_handler(config)
      end

    %{state | installed?: true}
  end

  defp add_handler(config) do
    :logger.add_handler(@handler_id, Handler, %{
      level: :all,
      filter_default: :log,
      filters: [remote_gl: {&:logger_filters.remote_gl/2, :stop}],
      config: config
    })
  end
end
