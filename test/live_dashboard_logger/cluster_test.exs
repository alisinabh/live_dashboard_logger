Code.require_file("backend_helper.exs", __DIR__)

defmodule LiveDashboardLogger.ClusterTest do
  # Tails logs across real nodes. The test node becomes distributed for the
  # duration of this module (unless it already is) and the other nodes are
  # started with `:peer`.
  use LiveDashboardLogger.BackendCase, async: false

  @moduletag :cluster
  # See `LiveDashboardLogger.BackendCase` for why the logs are not captured.
  @moduletag capture_log: false
  @moduletag timeout: 120_000

  setup_all do
    started? = start_distribution!()
    {peer, node} = start_peer!(:library)

    on_exit(fn ->
      stop_peer(peer)
      if started?, do: Node.stop()
    end)

    {:ok, peer: peer, peer_node: node}
  end

  setup %{peer_node: peer_node} do
    await_idle_server(peer_node)
    :ok
  end

  describe "a peer with the library" do
    test "delivers its logs tagged with its node name", %{peer_node: peer_node} do
      marker = marker()

      server = subscribe!(peer_node, metadata: [:tag])
      assert node(server) == peer_node
      assert server == server_pid(peer_node)

      # The handler is active on the peer, and only there.
      assert handler_active?(peer_node)
      refute handler_active?()

      before = :os.system_time(:microsecond)
      logger = peer_log(peer_node, :warning, marker <> "from the peer", tag: "t-1", other: 2)
      assert node(logger) == peer_node

      assert_receive {LiveDashboardLogger, :logs, ^peer_node, logs, 0}, 10_000
      assert [%Log{} = log] = Enum.filter(logs, &marked?(&1, marker))

      assert log.node == peer_node
      assert log.level == :warning
      assert log.message == marker <> "from the peer"
      assert log.metadata == [tag: "t-1"]
      assert log.id == nil
      # Clocks of two nodes on one machine: allow a little slack.
      assert_in_delta log.time, before, 60_000_000

      # A line logged on the test node is not part of the peer's stream.
      Logger.info(marker <> "local")
      peer_log(peer_node, :info, marker <> "sentinel")
      logs = collect_until(marker <> "sentinel")
      refute Enum.any?(logs, &marked?(&1, marker <> "local"))
      assert Enum.all?(logs, &(&1.node == peer_node))

      assert :ok = Server.unsubscribe(peer_node)
      await_idle_server(peer_node)
      refute handler_active?(peer_node)
    end

    test "keeps every level and the order of the lines", %{peer_node: peer_node} do
      marker = marker()
      subscribe!(peer_node)

      levels = [:debug, :info, :notice, :warning, :error, :critical, :alert, :emergency]

      peer_eval(
        peer_node,
        """
        for {level, index} <- Enum.with_index(levels) do
          Logger.bare_log(level, marker <> Integer.to_string(index))
        end
        """,
        levels: levels,
        marker: marker
      )

      logs = collect(marker, length(levels), 10_000)
      assert Enum.map(logs, & &1.level) == levels
      assert Enum.map(logs, & &1.message) == Enum.map(0..7, &"#{marker}#{&1}")
    end

    test "a line logged by a process whose group leader is on another node belongs to that node",
         %{peer_node: peer_node} do
      marker = marker()
      subscribe!(peer_node)
      subscribe!(node())

      # `:erpc` runs the call in a process whose group leader is the caller's,
      # here on the test node. Like the default handler, ours skips the line on
      # the peer. `:logger` also hands such an event to the node of the group
      # leader, so the line shows up there instead, tagged with that node.
      assert :ok = :erpc.call(peer_node, Logger, :bare_log, [:error, marker <> "erpc on peer"])

      # The same in the other direction: a process of the test node whose
      # group leader is on the peer.
      peer_group_leader = local_group_leader(peer_node)
      assert node(peer_group_leader) == peer_node
      test = self()

      spawn_link(fn ->
        Process.group_leader(self(), peer_group_leader)
        Logger.error(marker <> "peer is group leader")
        send(test, :logged)
      end)

      assert_receive :logged, 5_000

      peer_log(peer_node, :info, marker <> "native on peer")
      Logger.info(marker <> "native on test node")

      logs = collect(marker, 4, 10_000)

      # Each line exactly once, on the node of its group leader.
      assert logs |> Enum.map(&{&1.node, &1.message}) |> Enum.sort() ==
               Enum.sort([
                 {node(), marker <> "erpc on peer"},
                 {peer_node, marker <> "peer is group leader"},
                 {peer_node, marker <> "native on peer"},
                 {node(), marker <> "native on test node"}
               ])

      refute_receive {LiveDashboardLogger, :logs, _, _, _}, 300
    end

    test "subscriptions to several nodes are independent", %{peer_node: peer_node} do
      marker = marker()
      local = node()

      peer_server = subscribe!(peer_node, metadata: [:tag])
      local_server = subscribe!(local)
      assert node(peer_server) == peer_node
      assert node(local_server) == local

      peer_log(peer_node, :info, marker <> "peer", tag: "p")
      Logger.info(marker <> "local", tag: "l")

      logs = collect(marker, 2, 10_000)
      assert %Log{metadata: [tag: "p"]} = Enum.find(logs, &(&1.node == peer_node))
      # The metadata keys are per node.
      assert %Log{metadata: []} = Enum.find(logs, &(&1.node == local))

      # Leaving one node does not end the other subscription.
      Server.unsubscribe(peer_node)
      await_idle_server(peer_node)
      assert handler_active?()

      peer_log(peer_node, :info, marker <> "after peer")
      Logger.info(marker <> "after local")
      logs = collect_until(marker <> "after local")
      refute Enum.any?(logs, &marked?(&1, marker <> "after peer"))
    end

    test "the handler on the peer is switched off when a subscriber on this node exits",
         %{peer_node: peer_node} do
      first = start_subscriber(peer_node)
      second = start_subscriber(peer_node)
      assert handler_active?(peer_node)
      assert map_size(server_state(peer_node).subscribers) == 2

      stop_subscriber(first, :kill)
      eventually(fn -> map_size(server_state(peer_node).subscribers) == 1 end)
      assert handler_active?(peer_node)

      stop_subscriber(second)
      await_idle_server(peer_node)
      refute handler_active?(peer_node)

      assert :erpc.call(peer_node, Process, :info, [server_pid(peer_node), :monitors]) ==
               {:monitors, []}
    end

    test "the handler on the peer is switched off when the node of a subscriber dies",
         %{peer_node: peer_node} do
      {_subscriber_peer, subscriber_node} = start_peer!(:library)

      subscriber =
        peer_eval(
          subscriber_node,
          """
          parent = self()

          pid =
            spawn(fn ->
              LiveDashboardLogger.Server.subscribe(target)

              receive do
                {LiveDashboardLogger, :subscribed, ^target, _} -> send(parent, {:subscribed, self()})
              end

              Process.sleep(:infinity)
            end)

          receive do
            {:subscribed, ^pid} -> pid
          after
            10_000 -> exit(:not_subscribed)
          end
          """,
          target: peer_node
        )

      assert node(subscriber) == subscriber_node
      assert Map.keys(server_state(peer_node).subscribers) == [subscriber]
      assert handler_active?(peer_node)
      refute handler_active?(subscriber_node)

      halt(subscriber_node)

      await_idle_server(peer_node, 15_000)
      refute handler_active?(peer_node)
    end

    test "a subscriber sees the server of the peer go down and can subscribe to the new one",
         %{peer_node: peer_node} do
      marker = marker()
      old = subscribe!(peer_node)
      ref = Process.monitor(old)

      true = :erpc.call(peer_node, Process, :exit, [old, :kill])
      assert_receive {:DOWN, ^ref, :process, ^old, :killed}, 10_000

      new =
        eventually(fn ->
          pid = server_pid(peer_node)
          pid != old and pid
        end)

      # The new server knows nothing about the old subscription.
      assert server_state(peer_node).subscribers == %{}
      refute handler_active?(peer_node)
      peer_log(peer_node, :info, marker <> "nobody listens")
      refute_receive {LiveDashboardLogger, _, _, _, _}, 300

      assert subscribe!(peer_node) == new
      peer_log(peer_node, :info, marker <> "again")
      assert %Log{node: ^peer_node} = collect_one(marker <> "again", 10_000)
    end

    test "lines logged in a tight loop on the peer are delivered or counted", %{
      peer_node: peer_node
    } do
      marker = marker()
      subscribe!(peer_node)
      total = 20_000

      peer_eval(
        peer_node,
        """
        for index <- 1..total, do: Logger.bare_log(:info, marker <> Integer.to_string(index))
        :ok
        """,
        [total: total, marker: marker],
        60_000
      )

      {batches, received, dropped} = collect_total(total, 30_000)
      assert received + dropped == total, "received #{received}, dropped #{dropped}"
      assert received > 0

      for {logs, _} <- batches do
        assert length(logs) <= 1_000
        assert Enum.all?(logs, &(&1.node == peer_node))
      end

      refute_receive {LiveDashboardLogger, :logs, _, _, _}, 300
    end
  end

  describe "a peer without the library" do
    test "ignores subscribe and unsubscribe, and the caller is not affected" do
      marker = marker()
      {_peer, bare_node} = start_peer!(:bare)

      # It really is a node of the cluster that knows nothing about us.
      assert bare_node in Node.list()
      assert :erpc.call(bare_node, :erlang, :whereis, [Server]) == :undefined
      assert :erpc.call(bare_node, :code, :which, [Server]) == :non_existing

      assert :ok = Server.subscribe(bare_node, metadata: [:request_id])
      assert :ok = Server.subscribe(bare_node)
      refute_receive {LiveDashboardLogger, :subscribed, _, _}, 500
      assert :ok = Server.unsubscribe(bare_node)

      # Nothing happened over there...
      assert :erpc.call(bare_node, :erlang, :whereis, [Server]) == :undefined
      refute handler_active?(bare_node)
      assert bare_node in Node.list()

      # ...and nothing happened here: this process can still follow other nodes.
      subscribe!(node())
      Logger.info(marker)
      assert %Log{} = collect_one(marker)
      refute_receive {LiveDashboardLogger, :subscribed, _, _}, 100
    end
  end

  describe "a peer that dies" do
    test "takes its server down, which the subscriber notices through its monitor" do
      marker = marker()
      {_peer, doomed_node} = start_peer!(:library)

      server = subscribe!(doomed_node)
      ref = Process.monitor(server)
      peer_log(doomed_node, :info, marker <> "alive")
      assert %Log{node: ^doomed_node} = collect_one(marker <> "alive", 10_000)

      halt(doomed_node)
      assert_receive {:DOWN, ^ref, :process, ^server, :noconnection}, 15_000

      # Subscribing to the dead node is harmless and stays unanswered.
      assert :ok = Server.subscribe(doomed_node)
      assert :ok = Server.unsubscribe(doomed_node)
      refute_receive {LiveDashboardLogger, _, _, _}, 300
      refute_receive {LiveDashboardLogger, _, _, _, _}, 10

      # The subscriber is fine and can still follow its own node.
      subscribe!(node())
      Logger.info(marker <> "local")
      assert %Log{} = collect_one(marker <> "local")
    end
  end

  ## Distribution

  # Returns whether distribution was started here (and so must be stopped).
  defp start_distribution! do
    if Node.alive?() do
      false
    else
      start_epmd!()
      name = :"ldl_test_#{System.pid()}_#{System.unique_integer([:positive])}@127.0.0.1"
      start_node!(name, 20)
      true
    end
  end

  defp start_epmd! do
    epmd =
      System.find_executable("epmd") ||
        [:code.root_dir(), "erts-*", "bin", "epmd"]
        |> Path.join()
        |> Path.wildcard()
        |> List.first()

    if epmd == nil do
      raise "the cluster tests need distribution, but the epmd executable was not found. " <>
              "Start epmd, or run the tests with a node name (elixir --sname ... -S mix test)."
    end

    case System.cmd(epmd, ["-daemon"], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {output, status} ->
        raise "the cluster tests need distribution, but `#{epmd} -daemon` failed " <>
                "with status #{status}: #{output}"
    end
  end

  # epmd may need a moment before it accepts registrations.
  defp start_node!(name, attempts) do
    case Node.start(name, :longnames) do
      {:ok, _} ->
        :ok

      {:error, _reason} when attempts > 1 ->
        Process.sleep(250)
        start_node!(name, attempts - 1)

      {:error, reason} ->
        raise "the cluster tests could not start distribution as #{inspect(name)}: " <>
                "#{inspect(reason)}. Is epmd running and is 127.0.0.1 reachable?"
    end
  end

  ## Peers

  # `:library` peers have the code paths of this node and the application
  # started; `:bare` peers are plain Erlang nodes.
  defp start_peer!(kind) do
    [_, host] = node() |> Atom.to_string() |> String.split("@")

    options = %{
      name: :"ldl_#{kind}_#{System.pid()}_#{System.unique_integer([:positive])}",
      host: String.to_charlist(host),
      longnames: :net_kernel.longnames(),
      args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())],
      wait_boot: 30_000
    }

    {peer, node} =
      case :peer.start(options) do
        {:ok, peer, node} ->
          {peer, node}

        {:error, reason} ->
          raise "could not start a #{kind} peer node (#{inspect(options)}): #{inspect(reason)}"
      end

    on_exit(fn -> stop_peer(peer) end)

    if kind == :library do
      :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()], 30_000)

      {:ok, _} =
        :erpc.call(node, :application, :ensure_all_started, [:live_dashboard_logger], 60_000)

      # Its console output would end up in the output of the tests.
      _ = :erpc.call(node, :logger, :remove_handler, [:default], 30_000)
      true = is_pid(server_pid(node))
    end

    {peer, node}
  end

  defp stop_peer(peer) do
    :peer.stop(peer)
  catch
    _, _ -> :ok
  end

  # Takes the node down abruptly, like a crash would.
  defp halt(node) do
    :erpc.cast(node, :erlang, :halt, [])
    eventually(fn -> node not in Node.list() end, 15_000, "#{inspect(node)} did not go down")
  end

  # Runs Elixir code on a peer, in a process that belongs to that node.
  #
  # A process started through `:erpc` has its group leader on the calling
  # node, and the handler of the peer skips what it logs (see the test about
  # group leaders). So the code runs in a process whose group leader is local
  # to the peer.
  defp peer_eval(node, code, bindings, timeout \\ 30_000) do
    wrapped = """
    parent = self()
    reference = make_ref()

    spawn(fn ->
      Process.group_leader(self(), group_leader)
      {result, _} = Code.eval_string(code, bindings)
      send(parent, {reference, result})
    end)

    receive do
      {^reference, result} -> result
    after
      timeout -> exit(:peer_eval_timeout)
    end
    """

    bindings = [
      code: code,
      bindings: bindings,
      group_leader: local_group_leader(node),
      timeout: timeout
    ]

    {result, _} = :erpc.call(node, Code, :eval_string, [wrapped, bindings], timeout + 5_000)
    result
  end

  # Logs one line on the peer and returns the pid that logged it.
  defp peer_log(node, level, message, metadata \\ []) do
    peer_eval(
      node,
      """
      Logger.bare_log(level, message, metadata)
      self()
      """,
      level: level,
      message: message,
      metadata: metadata
    )
  end

  # A group leader that lives on the peer itself.
  defp local_group_leader(node) do
    case :erpc.call(node, :erlang, :whereis, [:user], 5_000) do
      pid when is_pid(pid) ->
        pid

      :undefined ->
        # The group leader of the application's processes is local too.
        {:group_leader, pid} = :erpc.call(node, Process, :info, [server_pid(node), :group_leader])
        pid
    end
  end
end
