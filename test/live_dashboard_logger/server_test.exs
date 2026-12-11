Code.require_file("backend_helper.exs", __DIR__)

defmodule LiveDashboardLogger.ServerTest do
  # The server installs a handler in the global `:logger`, so these tests can
  # not run concurrently with anything else.
  use LiveDashboardLogger.BackendCase, async: false

  # See `LiveDashboardLogger.BackendCase` for why the logs are not captured.
  @moduletag capture_log: false

  @levels [:debug, :info, :notice, :warning, :error, :critical, :alert, :emergency]

  defmodule NullHandler do
    @moduledoc false
    def log(_event, _config), do: :ok
  end

  describe "subscribe/2 and unsubscribe/1" do
    test "the server acknowledges a subscription" do
      node = node()
      server = Process.whereis(Server)

      assert :ok = Server.subscribe(node)
      assert_receive {LiveDashboardLogger, :subscribed, ^node, ^server}, 5_000
    end

    test "the handler is active only while there is a subscriber" do
      marker = marker()
      refute handler_active?()

      subscribe!()
      assert handler_active?()

      assert {:ok, config} = :logger.get_handler_config(Server.handler_id())
      assert config.module == Handler
      assert config.level == :all

      assert :ok = Server.unsubscribe(node())
      assert server_state().subscribers == %{}
      refute handler_active?()

      # From here on the handler is not even called: nothing reaches the server.
      for index <- 1..100, do: Logger.info("#{marker}#{index}")
      assert %{buffer: [], buffered: 0, dropped: 0} = server_state()
      assert Process.info(Process.whereis(Server), :message_queue_len) == {:message_queue_len, 0}
    end

    test "the handler is switched off when the subscriber exits" do
      subscriber = start_subscriber()
      assert handler_active?()

      stop_subscriber(subscriber)
      await_idle_server()
      refute handler_active?()
    end

    test "the handler is switched off when the subscriber is killed" do
      subscriber = start_subscriber()
      assert handler_active?()

      stop_subscriber(subscriber, :kill)
      await_idle_server()
      refute handler_active?()
    end

    test "a subscriber that is already dead when the request arrives leaves nothing behind" do
      for _ <- 1..20 do
        pid = spawn(fn -> Server.subscribe(node()) end)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
      end

      await_idle_server()
      assert Process.info(Process.whereis(Server), :monitors) == {:monitors, []}
    end

    test "two subscribers receive the same batches and the handler stays until the last leaves" do
      marker = marker()
      other = start_subscriber()
      subscribe!()

      Logger.info(marker <> "both")
      assert [%Log{message: message}] = collect(marker)
      assert [%Log{message: ^message}] = collect_forwarded(other, marker)

      # The first one leaves: the other keeps receiving.
      Server.unsubscribe(node())
      assert map_size(server_state().subscribers) == 1
      assert handler_active?()

      Logger.info(marker <> "one left")
      assert [%Log{}] = collect_forwarded(other, marker <> "one left")
      refute_receive {LiveDashboardLogger, :logs, _, _, _}, 50

      stop_subscriber(other)
      await_idle_server()
      refute handler_active?()
    end

    test "subscribing again is idempotent: one subscription, one monitor, one copy of each line" do
      marker = marker()
      server = Process.whereis(Server)

      for _ <- 1..5, do: subscribe!()

      assert map_size(server_state().subscribers) == 1
      assert Process.info(server, :monitors) == {:monitors, [process: self()]}

      Logger.info(marker <> "once")
      Logger.info(marker <> "sentinel")
      logs = collect_until(marker <> "sentinel")
      assert Enum.count(logs, &marked?(&1, marker <> "once")) == 1

      # A single unsubscribe ends it.
      Server.unsubscribe(node())
      assert server_state().subscribers == %{}
      assert Process.info(server, :monitors) == {:monitors, []}
      refute handler_active?()
    end

    test "unsubscribing without a subscription does nothing" do
      server = Process.whereis(Server)

      assert :ok = Server.unsubscribe(node())
      assert server_state().subscribers == %{}
      assert Process.whereis(Server) == server
      refute handler_active?()
    end

    test "no batch is delivered after unsubscribing" do
      marker = marker()
      other = start_subscriber()
      subscribe!()
      Server.unsubscribe(node())
      # The request above was handled once this returns.
      server_state()

      Logger.info(marker)
      assert [%Log{}] = collect_forwarded(other, marker)
      refute_receive {LiveDashboardLogger, :logs, _, _, _}, 50
    end

    test "subscribing to a node that does not exist neither fails nor answers" do
      assert :ok = Server.subscribe(:"ldl_missing@127.0.0.1", metadata: [:request_id])
      assert :ok = Server.unsubscribe(:"ldl_missing@127.0.0.1")
      refute_receive {LiveDashboardLogger, :subscribed, _, _}, 200
    end

    test "requests the server does not understand are ignored" do
      server = Process.whereis(Server)
      ref = Process.monitor(server)

      # What a different version of the library, or a confused caller, could send.
      GenServer.cast(Server, :garbage)
      GenServer.cast(Server, {:subscribe, :not_a_pid, []})
      GenServer.cast(Server, {:subscribe, self(), [], :extra})
      GenServer.cast(Server, {:unsubscribe, :not_a_pid})
      GenServer.cast(Server, {:unsubscribe, self(), :extra})
      send(server, :garbage)
      send(server, {:log, :not_a_log})
      send(server, {:DOWN, make_ref(), :process, self(), :normal})

      assert GenServer.call(Server, :garbage) == {:error, :unknown_request}

      refute_receive {:DOWN, ^ref, :process, ^server, _}, 200
      assert Process.whereis(Server) == server
      # The stray line above is never delivered to anyone.
      assert %{subscribers: subscribers} = server_state()
      assert subscribers == %{}
    end

    test "odd subscription options do not crash the server" do
      server = Process.whereis(Server)
      ref = Process.monitor(server)

      for opts <- [
            5,
            :atom,
            "binary",
            %{metadata: [:a]},
            [:not, :a, :keyword],
            [metadata: [:a | :b]],
            [metadata: "request_id"],
            [metadata: %{a: 1}],
            [metadata: [1, "two", {:three}, :four]],
            [metadata: nil],
            [unknown: true]
          ] do
        assert :ok = Server.subscribe(node(), opts)
        # Whatever the options were, the caller is subscribed and told so.
        assert_receive {LiveDashboardLogger, :subscribed, _, ^server},
                       1_000,
                       "no acknowledgement for options #{inspect(opts)}"
      end

      refute_receive {:DOWN, ^ref, :process, ^server, _}, 100
      assert Process.whereis(Server) == server
      assert Process.alive?(server)

      # Only the atoms of a `:metadata` list are kept.
      subscribe!(node(), metadata: [1, "two", {:three}, :four])
      assert %{metadata: [:four]} = server_state().subscribers[self()]

      # A single key is accepted too.
      subscribe!(node(), metadata: :request_id)
      assert %{metadata: [:request_id]} = server_state().subscribers[self()]
    end
  end

  describe "the :exclude_self option" do
    test "leaves out the lines the subscriber logs itself" do
      marker = marker()
      subscribe!(node(), exclude_self: true)

      Logger.info("#{marker} mine")
      Task.await(Task.async(fn -> Logger.info("#{marker} theirs") end))

      assert %Log{message: message} = collect_one(marker)
      assert message == "#{marker} theirs"
    end
  end

  describe "other users of :logger" do
    # `:logger.remove_handler/1` is not safe to call while another handler is
    # being removed: each call writes back the list of handlers it read when
    # it started, so one of the two ids comes back, without its configuration.
    # It can not be removed any more, adding the handler again lists it twice,
    # so every line is delivered twice, and on OTP 27
    # `:logger.get_handler_config/0` raises from then on. Plain OTP 27, 28 and
    # 29 leave such an id behind.
    #
    # A server that removed its handler whenever the last subscriber left ran
    # into this as soon as something else removed a handler at that moment,
    # which is what ExUnit does around every test with `capture_log`. This
    # test fails in its first round with such a server.
    test "the last subscriber leaving while another handler is removed keeps :logger consistent" do
      for round <- 1..200 do
        other = :"ldl_other_handler_#{round}"
        :ok = :logger.add_handler(other, NullHandler, %{})
        subscribe!()

        Server.unsubscribe(node())
        :ok = :logger.remove_handler(other)
        # The server is done with the request above once this returns.
        server_state()

        ids = handler_ids()
        refute other in ids, "#{inspect(other)} is still listed in round #{round}"
        assert Enum.count(ids, &(&1 == Server.handler_id())) <= 1

        for id <- ids do
          assert {:ok, _} = :logger.get_handler_config(id), "round #{round}"
        end
      end

      assert is_list(:logger.get_handler_config())
    end

    test "a handler that something else removed is installed again on the next subscription" do
      marker = marker()
      server = Process.whereis(Server)
      subscribe!()
      Server.unsubscribe(node())
      server_state()

      :ok = :logger.remove_handler(Server.handler_id())

      subscribe!()
      assert Process.whereis(Server) == server
      assert handler_active?()

      Logger.info("#{marker} again")
      assert %Log{message: message} = collect_one(marker)
      assert message == "#{marker} again"
    end
  end

  describe "log lines" do
    test "carry the real level" do
      marker = marker()
      subscribe!()

      for level <- @levels do
        :logger.log(level, marker <> "erlang #{level}")
        Logger.log(level, marker <> "elixir #{level}")
      end

      Logger.debug(marker <> "macro debug")
      Logger.info(marker <> "macro info")
      Logger.notice(marker <> "macro notice")
      Logger.warning(marker <> "macro warning")
      Logger.error(marker <> "macro error")
      Logger.critical(marker <> "macro critical")
      Logger.alert(marker <> "macro alert")
      Logger.emergency(marker <> "macro emergency")
      :logger.critical(marker <> "function critical")
      :logger.notice(marker <> "function notice")

      logs = collect(marker, 2 * length(@levels) + 10)

      for %Log{level: level, message: message} <- logs do
        assert message |> String.replace_prefix(marker, "") |> String.split(" ") |> List.last() ==
                 Atom.to_string(level)
      end

      assert logs |> Enum.map(& &1.level) |> Enum.uniq() |> Enum.sort() == Enum.sort(@levels)
    end

    test "have id, time and node set, and no metadata unless requested" do
      marker = marker()
      subscribe!()

      before = :os.system_time(:microsecond)
      Logger.info(marker, request_id: "abc")
      later = :os.system_time(:microsecond)

      assert %Log{id: nil, level: :info, message: ^marker, metadata: []} =
               log = collect_one(marker)

      assert log.node == node()
      assert is_integer(log.time)
      assert log.time >= before and log.time <= later
    end

    test "arrive in the order they were logged" do
      marker = marker()
      subscribe!()

      for index <- 1..300, do: Logger.info("#{marker}#{index}")

      logs = collect(marker, 300)
      assert Enum.map(logs, & &1.message) == Enum.map(1..300, &"#{marker}#{&1}")

      times = Enum.map(logs, & &1.time)
      assert times == Enum.sort(times)
    end

    test "are delivered in batches rather than one message per line" do
      marker = marker()
      subscribe!()

      for index <- 1..500, do: Logger.info("#{marker}#{index}")

      {batches, received, 0} = collect_total(500)
      assert received == 500
      assert length(batches) < 50
    end

    test "format every kind of message as text" do
      marker = marker()
      subscribe!()

      Logger.info(marker <> "1 elixir string")
      Logger.info([marker, "2 ", [?i, "o"], ~c"data"])
      Logger.info(fn -> marker <> "3 lazy" end)
      Logger.info(fn -> {marker <> "4 lazy with metadata", [extra: 1]} end)
      :logger.info(String.to_charlist(marker) ++ ~c"5 erlang ~p ~s ~w", [1, "two", :three])
      :logger.info(String.to_charlist(marker <> "6 charlist"))
      :logger.info(%{step: {7, marker}})
      :logger.info(marker: marker, step: 8)
      Logger.info(marker: marker, step: 9)
      Logger.info(%{step: {10, marker}})

      :logger.info(%{step: 11}, %{
        report_cb: fn report -> {~c"~s~p report_cb/1", [marker, report.step]} end
      })

      :logger.info(%{step: 12}, %{
        report_cb: fn report, _config -> "#{marker}#{report.step} report_cb/2" end
      })

      Logger.info(marker <> "13 multi\n  line\n\nmessage\n")
      Logger.info(marker <> "14 héllo wörld ✓ 日本語")

      messages = marker |> collect(14) |> Enum.map(& &1.message)

      assert Enum.all?(messages, &(is_binary(&1) and String.valid?(&1)))

      assert messages == [
               marker <> "1 elixir string",
               marker <> "2 iodata",
               marker <> "3 lazy",
               marker <> "4 lazy with metadata",
               marker <> "5 erlang 1 two :three",
               marker <> "6 charlist",
               "[step: {7, #{inspect(marker)}}]",
               "[marker: #{inspect(marker)}, step: 8]",
               "[marker: #{inspect(marker)}, step: 9]",
               "[step: {10, #{inspect(marker)}}]",
               marker <> "11 report_cb/1",
               marker <> "12 report_cb/2",
               marker <> "13 multi\n  line\n\nmessage\n",
               marker <> "14 héllo wörld ✓ 日本語"
             ]
    end

    test "survive messages that can not be formatted, in the logging process too" do
      marker = marker()
      # The lines are recognized by the process that logged them, because a
      # message that is not text does not show the marker.
      subscribe!(node(), metadata: [:pid])
      test = self()

      {pid, ref} =
        spawn_monitor(fn ->
          Logger.info(<<marker::binary, 255, 254, 0>>)
          Logger.info([marker, <<255>>, "x"])
          Logger.info([marker | "improper"])
          :logger.info(String.to_charlist(marker) ++ ~c"~p ~p", [:too_few])
          :logger.info(%{marker: marker}, %{report_cb: fn _ -> raise "boom" end})
          :logger.info(%{marker: marker}, %{report_cb: fn _ -> throw(:boom) end})
          :logger.info(%{marker: marker}, %{report_cb: fn _ -> exit(:boom) end})
          :logger.info(%{marker: marker}, %{report_cb: fn _ -> :not_a_format end})
          :logger.info(%{marker: marker}, %{report_cb: fn _, _ -> :not_chardata end})
          :logger.info(%{marker: marker}, %{report_cb: :not_a_function})
          :logger.info(%{marker: marker, pid: self(), ref: make_ref(), fun: fn -> :ok end})
          :logger.info(%{marker: marker, binary: <<255, 254>>, bits: <<1::3>>})
          :logger.info(marker: marker, improper: [1 | 2])
          Logger.info(marker <> "done")
          send(test, :logged_everything)
        end)

      assert_receive :logged_everything, 5_000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      logs =
        (marker <> "done")
        |> collect_until()
        |> Enum.filter(&(&1.metadata[:pid] == inspect(pid)))

      assert length(logs) == 14, inspect(Enum.map(logs, & &1.message), limit: :infinity)
      assert List.last(logs).message == marker <> "done"

      for %Log{level: level, message: message} <- logs do
        assert level == :info
        assert is_binary(message)
        assert String.valid?(message)
      end

      # `:logger` removes a handler that raises: ours is still there.
      assert handler_active?()
    end

    test "truncate very long messages to valid text" do
      marker = marker()
      subscribe!()
      limit = Application.fetch_env!(:logger, :truncate)
      assert is_integer(limit)

      Logger.info(marker <> String.duplicate("€", 100_000))
      Logger.info(marker <> "sentinel")

      assert [%Log{message: long}, %Log{}] = collect(marker, 2)
      assert String.valid?(long)
      assert byte_size(long) <= limit + byte_size(" (truncated)")
      assert String.starts_with?(long, marker <> "€€€")
    end

    test "include crash reports translated by Logger" do
      marker = marker()
      subscribe!()

      {:ok, pid} = Task.start(fn -> raise marker <> "boom" end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

      assert %Log{level: :error, message: message} = collect_one(marker)
      assert message =~ "Task #{inspect(pid)}"
      assert message =~ "terminating"
      assert message =~ "(RuntimeError) #{marker}boom"
    end

    test "respect the primary level of the logger" do
      marker = marker()
      subscribe!()

      Logger.configure(level: :warning)
      Logger.info(marker <> "info")
      Logger.notice(marker <> "notice")
      :logger.info(marker <> "erlang info")
      Logger.warning(marker <> "warning")
      Logger.error(marker <> "sentinel")

      logs = collect_until(marker <> "sentinel")

      assert logs |> Enum.filter(&marked?(&1, marker)) |> Enum.map(&{&1.level, &1.message}) == [
               warning: marker <> "warning",
               error: marker <> "sentinel"
             ]

      # And the handler did not change the primary level.
      assert Logger.level() == :warning

      Logger.configure(level: :debug)
      Logger.debug(marker <> "debug again")
      assert %Log{level: :debug} = collect_one(marker <> "debug again")
    end
  end

  describe "metadata" do
    test "only the requested keys are included" do
      marker = marker()
      subscribe!(node(), metadata: [:request_id, :user_id])

      Logger.info(marker <> "1", request_id: "req-1", user_id: 42, secret: "hidden")
      Logger.info(marker <> "2", user_id: 43)
      Logger.info(marker <> "3", secret: "hidden")

      assert [one, two, three] = collect(marker, 3)
      assert Enum.sort(one.metadata) == [request_id: "req-1", user_id: "42"]
      assert two.metadata == [user_id: "43"]
      assert three.metadata == []
    end

    test "process metadata and the keys set by Logger can be requested" do
      marker = marker()
      subscribe!(node(), metadata: [:request_id, :pid, :file, :line, :mfa, :domain])

      Logger.metadata(request_id: "from-process")
      Logger.info(marker)

      assert %Log{metadata: metadata} = collect_one(marker)
      assert metadata[:request_id] == "from-process"
      assert metadata[:pid] == inspect(self())
      assert metadata[:file] =~ "server_test.exs"
      assert metadata[:line] =~ ~r/^\d+$/
      assert metadata[:mfa] =~ "LiveDashboardLogger.ServerTest"
      assert metadata[:domain] == "[:elixir]"
      assert Enum.all?(metadata, fn {key, value} -> is_atom(key) and is_binary(value) end)
    end

    test "the keys are the union of what the subscribers requested" do
      marker = marker()
      other = start_subscriber(node(), metadata: [:b, :c])
      subscribe!(node(), metadata: [:a, :b])

      assert {:ok, %{config: %{metadata: keys}}} =
               :logger.get_handler_config(Server.handler_id())

      assert Enum.sort(keys) == [:a, :b, :c]

      Logger.info(marker, a: 1, b: 2, c: 3, d: 4)

      assert %Log{metadata: metadata} = collect_one(marker)
      assert Enum.sort(metadata) == [a: "1", b: "2", c: "3"]
      assert [%Log{metadata: ^metadata}] = collect_forwarded(other, marker)

      # When a subscriber leaves, its keys leave with it.
      stop_subscriber(other)
      eventually(fn -> map_size(server_state().subscribers) == 1 end)

      Logger.info(marker <> "after", a: 1, b: 2, c: 3, d: 4)
      assert %Log{metadata: metadata} = collect_one(marker <> "after")
      assert Enum.sort(metadata) == [a: "1", b: "2"]
    end

    test "subscribing again replaces the keys of the subscriber" do
      marker = marker()

      subscribe!(node(), metadata: [:a])
      Logger.info(marker <> "1", a: 1, b: 2)
      assert %Log{metadata: [a: "1"]} = collect_one(marker <> "1")

      subscribe!(node(), metadata: [:b])
      Logger.info(marker <> "2", a: 1, b: 2)
      assert %Log{metadata: [b: "2"]} = collect_one(marker <> "2")

      subscribe!(node())
      Logger.info(marker <> "3", a: 1, b: 2)
      assert %Log{metadata: []} = collect_one(marker <> "3")
    end

    test "values of any type become short valid strings" do
      marker = marker()
      subscribe!(node(), metadata: [:value])

      # `{value, expected text}`, where `nil` stands for "any short valid text".
      values = [
        {"binary", "binary"},
        {"héllo ✓", "héllo ✓"},
        {:atom, "atom"},
        {true, "true"},
        {42, "42"},
        {-1.5, "-1.5"},
        {self(), inspect(self())},
        {{:tuple, 1}, "{:tuple, 1}"},
        {[1, 2, 3], "[1, 2, 3]"},
        {%{map: 1}, "%{map: 1}"},
        {<<255, 254, 0>>, "<<255, 254, 0>>"},
        {<<1::3>>, "<<1::size(3)>>"},
        {make_ref(), nil},
        {~c"charlist", nil},
        {fn -> :ok end, nil},
        {String.duplicate("é", 100_000), String.duplicate("é", 256) <> "…"},
        {String.duplicate(<<255>>, 100_000), nil},
        {Enum.to_list(1..100_000), nil},
        {Map.new(1..10_000, &{&1, &1}), nil},
        {List.duplicate(String.duplicate("x", 10_000), 100), nil},
        {10 ** 5_000, nil},
        {-(10 ** 5_000), nil},
        {String.to_atom(String.duplicate("a", 255)), String.duplicate("a", 255)},
        {{:error, %RuntimeError{message: String.duplicate("m", 50_000)}}, nil}
      ]

      for {{value, _expected}, index} <- Enum.with_index(values) do
        Logger.info("#{marker}#{index}.", value: value)
      end

      logs = collect(marker, length(values))

      for {%Log{metadata: metadata}, {value, expected}} <- Enum.zip(logs, values) do
        description = inspect(value, limit: 5, printable_limit: 20)

        assert [value: text] = metadata
        assert is_binary(text), "not a string for #{description}"
        assert String.valid?(text), "invalid text for #{description}"
        assert String.length(text) <= 257, "#{String.length(text)} characters for #{description}"
        if expected, do: assert(text == expected)
      end
    end
  end

  describe "under load" do
    test "a batch holds at most 1000 lines, the oldest ones, and the rest is counted" do
      marker = marker()
      server = subscribe!()

      # Nothing is flushed while the lines are queued, so they end up in one batch.
      while_suspended(server, fn ->
        for index <- 1..1_500, do: Logger.info("#{marker}#{index}")
      end)

      assert_receive {LiveDashboardLogger, :logs, _, logs, dropped}, 5_000
      assert length(logs) == 1_000
      assert dropped == 500
      assert Enum.map(logs, & &1.message) == Enum.map(1..1_000, &"#{marker}#{&1}")

      # The counter starts again for the next batch.
      Logger.info(marker <> "next")
      assert_receive {LiveDashboardLogger, :logs, _, [%Log{message: message}], 0}, 5_000
      assert message == marker <> "next"
    end

    test "the handler stops queueing when the server is behind and counts instead" do
      marker = marker()
      server = subscribe!()
      total = 6_000

      {elapsed, queued} =
        while_suspended(server, fn ->
          {elapsed, _} =
            :timer.tc(fn -> for index <- 1..total, do: Logger.info("#{marker}#{index}") end)

          {:message_queue_len, queued} = Process.info(server, :message_queue_len)
          {elapsed, queued}
        end)

      # The queue of the server is bounded while it can not keep up.
      assert queued in 1_990..2_010

      {batches, received, dropped} = collect_total(total)
      assert received + dropped == total
      assert received == 1_000
      assert dropped == 5_000
      assert [{logs, _} | _] = batches
      assert Enum.map(logs, & &1.message) == Enum.map(1..1_000, &"#{marker}#{&1}")

      # Logging never waited for the server.
      assert elapsed < 10_000_000
      refute_receive {LiveDashboardLogger, :logs, _, _, _}, 300

      # And it recovers: later lines are delivered again, with nothing dropped.
      Logger.info(marker <> "recovered")
      assert_receive {LiveDashboardLogger, :logs, _, [%Log{message: message}], 0}, 5_000
      assert message == marker <> "recovered"
    end

    test "every line of a tight loop is either delivered or counted as dropped" do
      marker = marker()
      server = subscribe!()
      total = 30_000

      {elapsed, _} =
        :timer.tc(fn -> for index <- 1..total, do: Logger.info("#{marker}#{index}") end)

      assert elapsed < 20_000_000

      {batches, received, dropped} = collect_total(total)
      assert received + dropped == total, "received #{received}, dropped #{dropped}"
      assert received > 0

      for {logs, _dropped} <- batches do
        assert length(logs) <= 1_000
      end

      # The delivered lines are still in order.
      indexes =
        for {logs, _} <- batches, %Log{message: message} <- logs do
          message |> String.replace_prefix(marker, "") |> String.to_integer()
        end

      assert indexes == Enum.sort(indexes)
      assert indexes == Enum.uniq(indexes)

      # Nothing more arrives, so nothing was counted twice.
      refute_receive {LiveDashboardLogger, :logs, _, _, _}, 300
      assert Process.whereis(Server) == server
      assert {:message_queue_len, 0} = Process.info(server, :message_queue_len)
    end

    test "concurrent loggers: delivered plus dropped equals what was logged" do
      marker = marker()
      subscribe!()
      loggers = 8
      per_logger = 4_000

      tasks =
        for logger <- 1..loggers do
          Task.async(fn ->
            for index <- 1..per_logger, do: Logger.info("#{marker}#{logger}.#{index}")
            :done
          end)
        end

      assert Task.await_many(tasks, 30_000) == List.duplicate(:done, loggers)

      total = loggers * per_logger
      {batches, received, dropped} = collect_total(total)
      assert received + dropped == total, "received #{received}, dropped #{dropped}"
      refute_receive {LiveDashboardLogger, :logs, _, _, _}, 300

      # Per logging process the order is kept.
      by_logger =
        for {logs, _} <- batches, %Log{message: message} <- logs do
          [logger, index] =
            message |> String.replace_prefix(marker, "") |> String.split(".")

          {logger, String.to_integer(index)}
        end
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      for {_logger, indexes} <- by_logger do
        assert indexes == Enum.sort(indexes)
      end
    end
  end

  describe "server restarts" do
    test "a graceful stop removes the handler" do
      subscribe!()
      assert handler_active?()
      old = Process.whereis(Server)
      ref = Process.monitor(old)

      on_exit(fn -> Supervisor.restart_child(LiveDashboardLogger.Supervisor, Server) end)
      :ok = Supervisor.terminate_child(LiveDashboardLogger.Supervisor, Server)
      assert_receive {:DOWN, ^ref, :process, ^old, :shutdown}, 5_000
      refute handler_active?()

      # Subscribing while there is no server is harmless.
      assert :ok = Server.subscribe(node())
      refute_receive {LiveDashboardLogger, :subscribed, _, _}, 100

      assert handler_config() == nil

      {:ok, new} = Supervisor.restart_child(LiveDashboardLogger.Supervisor, Server)
      assert new != old
      assert subscribe!() == new
      assert handler_active?()
    end

    test "a killed server leaves a handler that is harmless, and its successor cleans up" do
      marker = marker()
      supervisor = Process.whereis(LiveDashboardLogger.Supervisor)
      old = subscribe!(node(), metadata: [:request_id])
      ref = Process.monitor(old)

      # Keep the supervisor from restarting the server right away, so the
      # window with a handler and no server can be observed.
      :ok = :sys.suspend(supervisor)
      on_exit(fn -> :sys.resume(supervisor) end)

      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, :killed}, 5_000
      assert Process.whereis(Server) == nil
      assert handler_active?()

      # Logging neither raises nor waits while the server is gone...
      {elapsed, _} =
        :timer.tc(fn ->
          for index <- 1..1_000 do
            Logger.info("#{marker}orphan #{index}", request_id: "abc")
            :logger.error(%{marker: marker, index: index})
          end
        end)

      assert elapsed < 5_000_000
      # ...and the handler did not fail: `:logger` would have removed it.
      assert handler_active?()

      :ok = :sys.resume(supervisor)
      new = eventually(fn -> Process.whereis(Server) end)
      assert new != old

      # The new server removed the stale handler and starts empty.
      assert %{subscribers: subscribers, buffer: [], dropped: 0} = server_state()

      assert subscribers == %{}
      assert handler_config() == nil

      # The previous subscriber is not carried over: it hears nothing, not
      # even an acknowledgement, until it subscribes again...
      other = start_subscriber()
      Logger.info(marker <> "after restart")
      assert [%Log{}] = collect_forwarded(other, marker <> "after restart")
      refute_receive {LiveDashboardLogger, _, _, _}, 50
      refute_receive {LiveDashboardLogger, _, _, _, _}, 50

      # ...which works, and the acknowledgement carries the new server.
      assert subscribe!(node(), metadata: [:request_id]) == new
      Logger.info(marker <> "again", request_id: "abc")
      # Nothing is counted as dropped for the lines the old handler discarded.
      assert_receive {LiveDashboardLogger, :logs, _, [%Log{} = log], 0}, 5_000
      assert log.message == marker <> "again"
      assert log.metadata == [request_id: "abc"]

      # None of the lines logged while there was no server show up later.
      Logger.info(marker <> "sentinel")
      logs = collect_until(marker <> "sentinel")
      refute Enum.any?(logs, &marked?(&1, marker <> "orphan"))
    end
  end

  describe "resources" do
    test "nothing accumulates over many subscribe and exit cycles" do
      marker = marker()
      server = Process.whereis(Server)
      handlers = Enum.sort(handler_ids() -- [Server.handler_id()])

      for round <- 1..300 do
        pid =
          spawn(fn ->
            Server.subscribe(node(), metadata: [:"key_#{rem(round, 7)}"])

            receive do
              {LiveDashboardLogger, :subscribed, _, _} -> :ok
            end

            Logger.info("#{marker}#{round}")

            case rem(round, 3) do
              0 -> Server.unsubscribe(node())
              1 -> :ok
              2 -> exit(:crash)
            end
          end)

        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
      end

      await_idle_server()

      assert Process.whereis(Server) == server
      assert Enum.sort(handler_ids() -- [Server.handler_id()]) == handlers
      assert Enum.count(handler_ids(), &(&1 == Server.handler_id())) <= 1
      assert Process.info(server, :monitors) == {:monitors, []}
      assert Process.info(server, :message_queue_len) == {:message_queue_len, 0}

      # The pending flush, if any, runs within the flush interval.
      eventually(fn -> server_state().timer == nil end)

      assert %{subscribers: subscribers, buffer: [], buffered: 0, dropped: 0} = server_state()

      assert subscribers == %{}
    end

    test "subscribing and unsubscribing repeatedly from one process leaves one monitor at most" do
      server = Process.whereis(Server)

      for _ <- 1..200 do
        Server.subscribe(node(), metadata: [:a])
        Server.subscribe(node(), metadata: [:b])
        Server.unsubscribe(node())
      end

      Server.subscribe(node(), metadata: [:c])
      assert %{subscribers: subscribers} = server_state()
      assert [{pid, %{metadata: [:c]}}] = Map.to_list(subscribers)
      assert pid == self()
      assert Process.info(server, :monitors) == {:monitors, [process: self()]}

      Server.unsubscribe(node())
      assert server_state().subscribers == %{}
      assert Process.info(server, :monitors) == {:monitors, []}
      refute handler_active?()

      # Every request was acknowledged.
      for _ <- 1..401, do: assert_received({LiveDashboardLogger, :subscribed, _, ^server})
      refute_received {LiveDashboardLogger, :subscribed, _, _}
    end
  end

  describe "concurrency" do
    test "a subscriber that logs for every batch is paced by the flush interval" do
      marker = marker()
      test = self()

      echo =
        spawn_link(fn ->
          Server.subscribe(node())

          echo = fn echo, count ->
            receive do
              {LiveDashboardLogger, :logs, _, _, _} ->
                Logger.info("#{marker}echo #{count}")
                send(test, {:echoed, count, System.monotonic_time(:millisecond)})
                echo.(echo, count + 1)

              :stop ->
                :ok

              _ ->
                echo.(echo, count)
            end
          end

          echo.(echo, 1)
        end)

      subscribe!()
      Logger.info(marker <> "start")

      assert_receive {:echoed, 1, first}, 5_000
      assert_receive {:echoed, 4, fourth}, 5_000
      # Three more rounds, each waiting for a flush: this is not a hot loop.
      assert fourth - first >= 200

      # The server is still responsive and the lines flow.
      assert [_ | _] = collect(marker <> "echo", 3)
      assert %{} = server_state()

      stop_subscriber(echo)
    end

    test "heavy logging while subscribers come and go does not deadlock" do
      marker = marker()
      server = Process.whereis(Server)

      loggers =
        for logger <- 1..6 do
          Task.async(fn ->
            for index <- 1..3_000 do
              Logger.info("#{marker}#{logger}.#{index}", request_id: index)
            end

            :done
          end)
        end

      churners =
        for churner <- 1..8 do
          Task.async(fn ->
            for round <- 1..40 do
              Server.subscribe(node(), metadata: [:request_id, :"key_#{churner}"])

              receive do
                {LiveDashboardLogger, :subscribed, _, _} -> :ok
              after
                5_000 -> exit(:no_acknowledgement)
              end

              Logger.info("#{marker}churner #{churner}.#{round}")

              receive do
                {LiveDashboardLogger, :logs, _, _, _} -> :ok
              after
                rem(round, 5) -> :ok
              end

              if rem(round, 2) == 0, do: Server.unsubscribe(node())
            end

            :done
          end)
        end

      crashers =
        for _ <- 1..40 do
          {pid, ref} =
            spawn_monitor(fn ->
              Server.subscribe(node())
              Logger.info(marker <> "crasher")
              exit(:kill)
            end)

          {pid, ref}
        end

      assert Task.await_many(loggers ++ churners, 60_000) == List.duplicate(:done, 14)

      for {pid, ref} <- crashers do
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
      end

      # Same server, nothing left behind, and it still works.
      assert Process.whereis(Server) == server
      await_idle_server()
      assert Process.info(server, :monitors) == {:monitors, []}

      subscribe!()
      Logger.info(marker <> "afterwards")
      assert %Log{} = collect_one(marker <> "afterwards")
    end
  end
end
