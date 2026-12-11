Code.require_file("backend_helper.exs", __DIR__)

defmodule LiveDashboardLogger.HandlerTest do
  # `Handler.log/2` is called directly here, with the configuration the server
  # installs, pointed at a process of the test. `server_test.exs` covers the
  # same code through `:logger`.
  use LiveDashboardLogger.BackendCase, async: false

  # See `LiveDashboardLogger.BackendCase` for why the logs are not captured.
  @moduletag capture_log: false

  @time 1_700_000_000_123_456

  setup do
    # Take the configuration from a real installation, so these tests follow
    # whatever the server puts in it.
    subscribe!()
    {:ok, handler_config} = :logger.get_handler_config(Server.handler_id())
    Server.unsubscribe(node())
    await_idle_server()

    counter = :atomics.new(1, signed: false)
    config = %{handler_config.config | server: self(), counter: counter, metadata: []}

    {:ok, handler_config: %{handler_config | config: config}, counter: counter}
  end

  defp event(msg, meta \\ %{}, level \\ :info) do
    %{
      level: level,
      msg: msg,
      meta: Map.merge(%{time: @time, pid: self(), gl: Process.group_leader()}, meta)
    }
  end

  defp with_config(handler_config, overrides) do
    %{handler_config | config: Map.merge(handler_config.config, Map.new(overrides))}
  end

  defp log!(event, handler_config) do
    assert Handler.log(event, handler_config) == :ok
    assert_received {:log, %Log{} = log}
    refute_received {:log, _}
    log
  end

  describe "the installed handler" do
    test "is configured like the default handler of Elixir with regard to remote group leaders",
         %{handler_config: handler_config} do
      assert handler_config.id == Server.handler_id()
      assert handler_config.module == Handler
      assert handler_config.level == :all
      assert handler_config.filter_default == :log
      assert [remote_gl: {filter, :stop}] = handler_config.filters
      assert filter == (&:logger_filters.remote_gl/2)
    end

    test "exports the callback :logger requires" do
      assert {:module, Handler} = Code.ensure_loaded(Handler)
      assert function_exported?(Handler, :log, 2)
    end
  end

  describe "log/2" do
    test "sends a Log to the server", %{handler_config: handler_config, counter: counter} do
      log = log!(event({:string, "hello"}), handler_config)

      assert log == %Log{
               id: nil,
               level: :info,
               message: "hello",
               time: @time,
               node: node(),
               metadata: []
             }

      assert :atomics.get(counter, 1) == 0
    end

    test "keeps the level as it is", %{handler_config: handler_config} do
      for level <- [:debug, :info, :notice, :warning, :error, :critical, :alert, :emergency] do
        assert %Log{level: ^level} = log!(event({:string, "x"}, %{}, level), handler_config)
      end
    end

    test "uses the current time when the event has none", %{handler_config: handler_config} do
      before = System.os_time(:microsecond)

      for meta <- [%{}, %{time: nil}, %{time: "12:00"}, %{time: 1.5}] do
        event = %{level: :info, msg: {:string, "x"}, meta: meta}
        assert %Log{time: time} = log!(event, handler_config)
        assert is_integer(time)
        assert time >= before and time <= System.os_time(:microsecond)
      end
    end

    test "formats the usual kinds of messages", %{handler_config: handler_config} do
      cases = [
        {{:string, "plain"}, %{}, "plain"},
        {{:string, ["io", ?d, ~c"ata", [" ", "nested"]]}, %{}, "iodata nested"},
        {{:string, ~c"charlist ünï ✓"}, %{}, "charlist ünï ✓"},
        {{:string, "héllo wörld ✓ 日本語"}, %{}, "héllo wörld ✓ 日本語"},
        {{:string, "multi\n  line\n\nmessage\n"}, %{}, "multi\n  line\n\nmessage\n"},
        {{:string, ""}, %{}, ""},
        {{~c"x ~p ~s ~w", [1, "two", :three]}, %{}, "x 1 two :three"},
        {{~c"no arguments", []}, %{}, "no arguments"},
        {{~c"unicode ~ts", ["✓"]}, %{}, "unicode ✓"},
        # A single key: the order of the keys of a map is not defined.
        {{:report, %{a: {1, "two"}}}, %{}, ~s([a: {1, "two"}])},
        {{:report, [a: 1, b: "two"]}, %{}, ~s([a: 1, b: "two"])},
        {{:report, %{a: 1}}, %{report_cb: fn report -> {~c"cb ~p", [report]} end}, "cb %{a: 1}"},
        {{:report, %{a: 1}}, %{report_cb: fn report, _config -> "cb2 #{report.a}" end}, "cb2 1"}
      ]

      for {msg, meta, expected} <- cases do
        assert %Log{message: message} = log!(event(msg, meta), handler_config)
        assert message == expected
      end
    end

    test "turns anything else into valid text without raising", %{
      handler_config: handler_config
    } do
      messages = [
        {:string, <<255, 254, 0>>},
        {:string, ["ok", <<255>>, "x"]},
        {:string, ["improper" | "list"]},
        {:string, [0x110000]},
        {:string, 5},
        {:string, :atom},
        {:string, nil},
        {:string, %{}},
        {:report, 5},
        {:report, self()},
        {:report, <<255>>},
        {:report, broken_struct()},
        {:report, [1 | 2]},
        {~c"~p ~p", [:too_few]},
        {~c"~p", :not_a_list},
        {~c"~q", [1]},
        {"binary format ~p", [1]},
        {:format, [1]},
        {5, 6},
        {:weird},
        {:a, :b, :c},
        :weird,
        nil,
        self(),
        <<255>>
      ]

      for msg <- messages do
        assert %Log{message: message} = log!(event(msg), handler_config)
        assert is_binary(message), "not a string for #{inspect(msg)}"
        assert String.valid?(message), "invalid text for #{inspect(msg)}"
      end

      report_callbacks = [
        fn _ -> raise "boom" end,
        fn _ -> throw(:boom) end,
        fn _ -> exit(:boom) end,
        fn _ -> :not_a_format end,
        fn _ -> {~c"~p ~p", [:too_few]} end,
        fn _ -> {:string, <<255>>} end,
        fn _, _ -> raise "boom" end,
        fn _, _ -> :not_chardata end,
        fn _, _ -> <<255, 254>> end,
        fn _, _, _ -> "wrong arity" end,
        :not_a_function,
        nil
      ]

      for report_cb <- report_callbacks do
        event = event({:report, %{a: 1}}, %{report_cb: report_cb})
        assert %Log{message: message} = log!(event, handler_config)
        assert is_binary(message), "not a string for #{inspect(report_cb)}"
        assert String.valid?(message), "invalid text for #{inspect(report_cb)}"
      end
    end

    test "truncates long messages to valid text", %{handler_config: handler_config} do
      limit = Application.fetch_env!(:logger, :truncate)
      assert is_integer(limit)

      for character <- ["a", "é", "€", "😀"] do
        long = String.duplicate(character, 50_000)

        for msg <- [{:string, long}, {~c"~ts", [long]}, {:report, %{value: long}}] do
          assert %Log{message: message} = log!(event(msg), handler_config)
          assert String.valid?(message)
          assert byte_size(message) <= limit + byte_size(" (truncated)")
        end
      end
    end

    test "never raises, whatever the event looks like", %{handler_config: handler_config} do
      events = [
        %{},
        %{level: :info},
        %{level: :info, meta: %{}},
        %{level: :info, msg: {:string, "x"}},
        %{msg: {:string, "x"}, meta: %{}},
        %{level: :info, msg: {:string, "x"}, meta: nil},
        %{level: :info, msg: {:string, "x"}, meta: []},
        %{level: :info, msg: {:string, "x"}, meta: [time: 1]},
        %{level: "info", msg: {:string, "x"}, meta: %{}},
        %{level: nil, msg: nil, meta: %{time: nil}},
        [level: :info, msg: {:string, "x"}, meta: %{}],
        {:info, "x", %{}},
        :event,
        nil,
        "event",
        self()
      ]

      handler_config = with_config(handler_config, metadata: [:a, :b])

      for event <- events do
        assert Handler.log(event, handler_config) == :ok
      end

      # Whatever was delivered for them is a Log with text in it.
      for {:log, log} <- flush_logs() do
        assert %Log{message: message} = log
        assert is_binary(message) and String.valid?(message)
      end
    end
  end

  describe "metadata" do
    test "only the configured keys are included, in that order, when present", %{
      handler_config: handler_config
    } do
      handler_config = with_config(handler_config, metadata: [:c, :a, :missing])
      meta = %{a: 1, b: 2, c: 3}

      assert %Log{metadata: [c: "3", a: "1"]} =
               log!(event({:string, "x"}, meta), handler_config)

      assert %Log{metadata: []} = log!(event({:string, "x"}), handler_config)
    end

    test "the standard keys of an event can be requested", %{handler_config: handler_config} do
      handler_config = with_config(handler_config, metadata: [:pid, :time, :gl, :mfa, :line])
      meta = %{mfa: {String, :length, 1}, line: 12}

      assert %Log{metadata: metadata} = log!(event({:string, "x"}, meta), handler_config)

      assert metadata == [
               pid: inspect(self()),
               time: Integer.to_string(@time),
               gl: inspect(Process.group_leader()),
               mfa: "{String, :length, 1}",
               line: "12"
             ]
    end

    test "values are converted to text", %{handler_config: handler_config} do
      handler_config = with_config(handler_config, metadata: [:value])

      cases = [
        {"binary", "binary"},
        {"", ""},
        {"héllo ✓ 日本語", "héllo ✓ 日本語"},
        {"multi\nline", "multi\nline"},
        {:atom, "atom"},
        {true, "true"},
        {0, "0"},
        {-42, "-42"},
        {1.5, "1.5"},
        {{:tuple, "two", 3}, ~s({:tuple, "two", 3})},
        {[1, 2, 3], "[1, 2, 3]"},
        {[a: 1], "[a: 1]"},
        {%{a: 1}, "%{a: 1}"},
        {~c"charlist", ~s(~c"charlist")},
        {<<255, 254, 0>>, "<<255, 254, 0>>"},
        {<<1::3>>, "<<1::size(3)>>"},
        {self(), inspect(self())},
        {{:error, :timeout}, "{:error, :timeout}"}
      ]

      for {value, expected} <- cases do
        assert %Log{metadata: [value: text]} =
                 log!(event({:string, "x"}, %{value: value}), handler_config)

        assert text == expected
      end
    end

    test "text is cut at 256 characters", %{handler_config: handler_config} do
      handler_config = with_config(handler_config, metadata: [:value])
      text = fn value -> log!(event({:string, "x"}, %{value: value}), handler_config).metadata end

      for character <- ["a", "é", "€", "😀", "é"] do
        exact = String.duplicate(character, 256)
        assert text.(exact) == [value: exact]
        assert text.(exact <> character) == [value: exact <> "…"]
        assert text.(String.duplicate(character, 10_000)) == [value: exact <> "…"]
      end
    end

    test "values of any size and shape become short valid text", %{
      handler_config: handler_config
    } do
      handler_config = with_config(handler_config, metadata: [:value])

      values = [
        String.duplicate("é", 1_000_000),
        String.duplicate(<<255>>, 1_000_000),
        String.duplicate("a", 300) <> <<255>>,
        <<0::size(1_000_001)>>,
        Enum.to_list(1..1_000_000),
        List.duplicate(String.duplicate("x", 10_000), 1_000),
        Map.new(1..100_000, &{&1, &1}),
        MapSet.new(1..100_000),
        List.to_tuple(Enum.to_list(1..100_000)),
        Enum.reduce(1..10_000, [], fn index, acc -> [index, acc] end),
        10 ** 10_000,
        -(10 ** 10_000),
        1.0e308,
        String.to_atom(String.duplicate("a", 255)),
        String.to_atom(String.duplicate("é", 255)),
        make_ref(),
        fn -> :ok end,
        &String.length/1,
        broken_struct(),
        [broken_struct()],
        Map.put(~D[2026-01-01], :year, :broken),
        {:error, %RuntimeError{message: String.duplicate("m", 100_000)}},
        %{__struct__: :not_a_module},
        [1 | 2],
        ~D[2026-01-01],
        1..10//3
      ]

      for value <- values do
        description = inspect(value, limit: 3, printable_limit: 20)

        assert %Log{metadata: [value: text]} =
                 log!(event({:string, "x"}, %{value: value}), handler_config)

        assert is_binary(text), "not a string for #{description}"
        assert String.valid?(text), "invalid text for #{description}"
        assert String.length(text) <= 257, "#{String.length(text)} characters for #{description}"
      end
    end
  end

  describe "when the server is behind" do
    test "lines over the queue limit are counted instead of sent", %{
      handler_config: handler_config,
      counter: counter
    } do
      # A server that never reads its messages.
      sink = spawn_link(fn -> Process.sleep(:infinity) end)
      handler_config = with_config(handler_config, server: sink, max_queue: 3)

      for index <- 1..10 do
        assert Handler.log(event({:string, "line #{index}"}), handler_config) == :ok
      end

      assert Process.info(sink, :message_queue_len) == {:message_queue_len, 3}
      assert :atomics.get(counter, 1) == 7

      {:messages, messages} = Process.info(sink, :messages)

      assert [
               {:log, %Log{message: "line 1"}},
               {:log, %Log{message: "line 2"}},
               {:log, %Log{message: "line 3"}}
             ] = messages
    end

    test "a line is not even formatted when it is going to be dropped", %{
      handler_config: handler_config,
      counter: counter
    } do
      test = self()
      handler_config = with_config(handler_config, max_queue: 0)

      event =
        event({:report, %{a: 1}}, %{
          report_cb: fn _ ->
            send(test, :formatted)
            {~c"x", []}
          end
        })

      assert Handler.log(event, handler_config) == :ok
      assert :atomics.get(counter, 1) == 1
      refute_received :formatted
      refute_received {:log, _}
    end

    test "a dead server counts as behind", %{handler_config: handler_config, counter: counter} do
      {dead, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}
      handler_config = with_config(handler_config, server: dead)

      for _ <- 1..5 do
        assert Handler.log(event({:string, "x"}), handler_config) == :ok
      end

      assert :atomics.get(counter, 1) == 5
      refute_received {:log, _}
    end
  end

  # A struct whose `Inspect` implementation raises.
  defp broken_struct do
    Map.put(MapSet.new(), :map, :broken)
  end

  defp flush_logs(acc \\ []) do
    receive do
      {:log, _} = message -> flush_logs([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
