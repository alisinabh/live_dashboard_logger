defmodule LiveDashboardLogger do
  @moduledoc """
  A "Live Logs" page for `Phoenix.LiveDashboard` that tails the logs of your
  application in real time.

  ## Setup

  Add the page to the `:additional_pages` of your `live_dashboard` route:

      live_dashboard "/dashboard",
        additional_pages: [
          live_logs: LiveDashboardLogger
        ]

  That is all. A "Live Logs" entry shows up in the dashboard menu. Nothing has
  to be added to your `Logger` configuration, and log lines are only collected
  while somebody has the page open.

  ## Options

  Options are given as a tuple:

      live_dashboard "/dashboard",
        additional_pages: [
          live_logs: {LiveDashboardLogger, metadata: [:request_id], limit: 2000}
        ]

    * `:metadata` - a list of `Logger` metadata keys to show next to each
      line. Defaults to `[]`.

    * `:limit` - how many lines are kept on the page. Older lines are removed
      as new ones arrive. Defaults to `1000`.

  ## Multiple nodes

  The page shows the logs of every connected node that runs this library,
  whichever node serves the dashboard, and prefixes each line with the name of
  its node when there is more than one. Nodes that join later are picked up
  within a few seconds. Nodes without the library are ignored.

  ## Content Security Policy

  The page ships its own small `<style>` and `<script>` tags. Both carry the
  nonces configured through the `:csp_nonce_assign_key` option of
  `live_dashboard`, and no inline `style` attributes are used.
  """

  use Phoenix.LiveDashboard.PageBuilder, refresher?: false

  alias LiveDashboardLogger.Server

  @levels [:debug, :info, :notice, :warning, :error]
  @default_limit 1000
  @resubscribe_interval 5_000

  # The browser confirms that it has applied the lines of a large batch, and
  # of any batch once this many milliseconds have passed, before more are sent.
  @ack_batch 50
  @ack_interval 2_000

  # How many lines wait for the browser at most, unless the page keeps more.
  @max_pending 1_000

  @impl true
  def init(opts) do
    if not Keyword.keyword?(opts) do
      raise ArgumentError,
            "LiveDashboardLogger expects a keyword list of options, got: #{inspect(opts)}"
    end

    opts = Keyword.validate!(opts, metadata: [], limit: @default_limit)
    metadata = opts[:metadata]
    limit = opts[:limit]

    if not (is_list(metadata) and Enum.all?(metadata, &is_atom/1)) do
      raise ArgumentError,
            "the :metadata option of LiveDashboardLogger must be a list of atoms, " <>
              "got: #{inspect(metadata)}"
    end

    if not (is_integer(limit) and limit > 0) do
      raise ArgumentError,
            "the :limit option of LiveDashboardLogger must be a positive integer, " <>
              "got: #{inspect(limit)}"
    end

    {:ok, %{metadata: metadata, limit: limit}}
  end

  @impl true
  def menu_link(_session, _capabilities) do
    {:ok, "Live Logs"}
  end

  @impl true
  def mount(_params, %{metadata: metadata, limit: limit}, socket) do
    socket =
      socket
      |> assign(
        metadata: metadata,
        limit: limit,
        utc?: Application.get_env(:logger, :utc_log, false) == true,
        level: :debug,
        query: "",
        wrap?: true,
        paused?: false,
        # node => monitor reference of its server. Not called `nodes`: the
        # dashboard shares this socket and assigns that key itself.
        servers: %{},
        show_node?: false,
        # The last `limit` lines received and the lines on the page, which a
        # filter can make older than that. Both newest first.
        buffer: [],
        visible: [],
        shown: 0,
        # Lines that wait for the browser, newest first.
        pending: [],
        awaiting_ack?: false,
        ack_requested_at: now(),
        dropped: 0,
        skipped: 0
      )
      |> stream(:logs, [])

    {:ok, if(connected?(socket), do: subscribe(socket), else: socket)}
  end

  @impl true
  def handle_info({__MODULE__, :subscribe}, socket) do
    {:noreply, subscribe(socket)}
  end

  def handle_info({__MODULE__, :subscribed, node, server}, socket) do
    servers = Map.put_new_lazy(socket.assigns.servers, node, fn -> Process.monitor(server) end)
    socket = assign(socket, :servers, servers)

    if map_size(servers) > 1 and not socket.assigns.show_node? do
      # Lines already on the page were rendered without their node name.
      {:noreply, socket |> assign(:show_node?, true) |> reset_stream()}
    else
      {:noreply, socket}
    end
  end

  def handle_info({__MODULE__, :logs, _node, logs, dropped}, socket) do
    socket = update(socket, :dropped, &(&1 + dropped))

    if socket.assigns.paused? do
      {:noreply, update(socket, :skipped, &(&1 + length(logs)))}
    else
      {:noreply, socket |> queue(logs) |> flush()}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    {:noreply,
     update(socket, :servers, &Map.reject(&1, fn {_node, node_ref} -> node_ref == ref end))}
  end

  def handle_info(_message, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("filter", %{"level" => level, "query" => query}, socket)
      when is_binary(query) do
    level = Enum.find(@levels, socket.assigns.level, &(Atom.to_string(&1) == level))

    if {level, query} == {socket.assigns.level, socket.assigns.query} do
      {:noreply, socket}
    else
      {:noreply, socket |> assign(level: level, query: query) |> reset_stream()}
    end
  end

  def handle_event("ack", _params, socket) do
    {:noreply, socket |> assign(:awaiting_ack?, false) |> flush()}
  end

  def handle_event("toggle_wrap", _params, socket) do
    {:noreply, update(socket, :wrap?, &(not &1))}
  end

  def handle_event("toggle_pause", _params, socket) do
    {:noreply, socket |> update(:paused?, &(not &1)) |> assign(:skipped, 0)}
  end

  def handle_event("clear", _params, socket) do
    socket =
      socket
      |> assign(buffer: [], visible: [], shown: 0, pending: [], dropped: 0, skipped: 0)
      |> assign(:show_node?, map_size(socket.assigns.servers) > 1)
      |> stream(:logs, [], reset: true)

    {:noreply, socket}
  end

  # Asks every node we have not heard from to send us its logs, and tries
  # again later. This is also what picks up nodes that connect afterwards and
  # servers that were restarted. Nodes without the library never answer.
  defp subscribe(socket) do
    %{servers: servers, metadata: metadata} = socket.assigns

    for node <- [node() | Node.list()], not is_map_key(servers, node) do
      Server.subscribe(node, metadata: metadata, exclude_self: true)
    end

    Process.send_after(self(), {__MODULE__, :subscribe}, @resubscribe_interval)
    socket
  end

  # Lines are not sent to the browser faster than it applies them. While it
  # is busy they wait here, and the oldest make room once there are too many.
  defp queue(socket, logs) do
    %{pending: pending, limit: limit, metadata: keys} = socket.assigns

    # A node sends the keys every open page asked for, so keep only ours.
    logs =
      for log <- logs do
        %{
          log
          | id: System.unique_integer([:positive, :monotonic]),
            metadata: Keyword.take(log.metadata, keys)
        }
      end

    {pending, overflow} = logs |> Enum.reverse(pending) |> Enum.split(max(limit, @max_pending))

    socket
    |> assign(:pending, pending)
    |> update(:dropped, &(&1 + length(overflow)))
  end

  defp flush(%{assigns: %{awaiting_ack?: false, pending: [_ | _] = pending}} = socket) do
    %{buffer: buffer, visible: visible, limit: limit} = socket.assigns
    new = pending |> filter(socket.assigns) |> Enum.take(limit)
    visible = Enum.take(new ++ visible, limit)

    socket
    |> assign(pending: [], buffer: Enum.take(pending ++ buffer, limit))
    |> assign(visible: visible, shown: length(visible))
    |> stream(:logs, Enum.reverse(new), limit: -limit)
    |> request_ack(length(new))
  end

  defp flush(socket), do: socket

  defp request_ack(socket, sent) do
    now = now()

    if sent >= @ack_batch or (sent > 0 and now - socket.assigns.ack_requested_at >= @ack_interval) do
      socket
      |> assign(awaiting_ack?: true, ack_requested_at: now)
      |> push_event("ldl:ack", %{})
    else
      socket
    end
  end

  defp reset_stream(socket) do
    %{buffer: buffer, visible: visible, limit: limit} = socket.assigns

    visible =
      (visible ++ buffer)
      |> Enum.uniq_by(& &1.id)
      |> filter(socket.assigns)
      |> Enum.sort_by(& &1.id, :desc)
      |> Enum.take(limit)

    socket
    |> assign(visible: visible, shown: length(visible))
    |> stream(:logs, Enum.reverse(visible), reset: true)
  end

  defp filter(logs, %{level: level, query: query, show_node?: show_node?}) do
    query = String.downcase(query)

    Enum.filter(logs, fn log ->
      Logger.compare_levels(log.level, level) != :lt and
        (query == "" or contains?(log, query, show_node?))
    end)
  end

  # The node name only counts when it is on the page.
  defp contains?(log, query, show_node?) do
    texts = [log.message | Keyword.values(log.metadata)]
    texts = if show_node?, do: [Atom.to_string(log.node) | texts], else: texts

    Enum.any?(texts, &String.contains?(String.downcase(&1), query))
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def render(assigns) do
    ~H"""
    <style nonce={@csp_nonces.style}>
      .ldl-toolbar, .ldl-filters, .ldl-actions, .ldl-check { display: flex; align-items: center; }
      .ldl-toolbar { flex-wrap: wrap; gap: .5rem; margin-bottom: .75rem; }
      .ldl-filters { flex: 1 1 18rem; gap: .5rem; min-width: 0; }
      .ldl-filters label, .ldl-check { margin: 0; font-size: .875rem; }
      .ldl-filters .custom-select { flex: none; width: auto; }
      .ldl-filters .form-control { flex: 1 1 8rem; width: auto; min-width: 0; max-width: 22rem; }
      .ldl-actions { gap: .5rem; margin-left: auto; }
      .ldl-actions .btn { min-width: 4.5rem; }
      .ldl-check { gap: .35rem; margin-right: .25rem; cursor: pointer; }

      .ldl-viewer { position: relative; }
      .ldl-box {
        height: calc(100vh - 25.5rem);
        min-height: 16rem;
        overflow: auto;
        padding: .5rem 0;
        border: 1px solid #e3e7ef;
        border-radius: 4px;
      }
      .ldl-box:focus-visible, .ldl-check input:focus-visible {
        outline: 2px solid #4575cf;
        outline-offset: 1px;
      }
      .ldl-lines {
        width: max-content;
        min-width: 100%;
        color: #2f3542;
        font-family: SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
        font-size: .75rem;
        line-height: 1.5;
      }
      .ldl-line { padding: .0625rem .75rem; white-space: nowrap; }
      .ldl-line:hover { background-color: #f6f7fa; }
      .ldl-message { white-space: pre; }
      .ldl-wrap .ldl-lines { width: auto; }
      .ldl-wrap .ldl-line { white-space: normal; overflow-wrap: anywhere; }
      .ldl-wrap .ldl-message { white-space: pre-wrap; }
      .ldl-level { display: inline-block; min-width: 9ch; }
      .ldl-time, .ldl-node, .ldl-meta, .ldl-empty, .ldl-status { color: #667085; }
      .ldl-debug { color: #5f6f8a; }
      .ldl-notice { color: #1c64b8; }
      .ldl-warning, .ldl-attention { color: #8a5300; }
      .ldl-error, .ldl-critical, .ldl-alert, .ldl-emergency { color: #c62828; }
      .ldl-critical .ldl-level, .ldl-alert .ldl-level, .ldl-emergency .ldl-level {
        font-weight: 700;
      }
      .ldl-empty { margin: 0; padding: 2rem .75rem; font-size: .875rem; text-align: center; }
      .ldl-jump { position: absolute; right: 1.25rem; bottom: .75rem; }
      .ldl-jump[hidden] { display: none; }
      .ldl-status {
        display: flex;
        flex-wrap: wrap;
        gap: .25rem 1rem;
        margin-top: .5rem;
        font-size: .8125rem;
      }
    </style>

    <script
      :type={Phoenix.LiveView.ColocatedHook}
      name=".Follow"
      runtime
      nonce={@csp_nonces.script}
    >
      {
        mounted() {
          this.box = this.el.querySelector(".ldl-box")
          this.jump = this.el.querySelector(".ldl-jump")
          this.following = true

          // Scrolling away from the bottom stops following, scrolling back resumes it.
          this.box.addEventListener("scroll", () => this.follow(this.atBottom()))

          this.jump.addEventListener("click", () => {
            this.follow(true)
            this.sync()
            this.box.focus({preventScroll: true})
          })

          // The server waits for this before it sends more lines.
          this.handleEvent("ldl:ack", () => this.pushEvent("ack", {}))

          this.observer = new MutationObserver(() => this.sync())
          this.observer.observe(this.box, {
            childList: true,
            subtree: true,
            attributes: true,
            attributeFilter: ["class"]
          })

          this.sync()
        },

        destroyed() {
          this.observer.disconnect()
        },

        atBottom() {
          return this.box.scrollHeight - this.box.scrollTop - this.box.clientHeight < 2
        },

        follow(following) {
          this.following = following
          this.jump.hidden = following
        },

        // Runs after the lines change.
        sync() {
          if (this.following) {
            this.box.scrollTop = this.box.scrollHeight
          } else if (this.atBottom()) {
            // Lines were removed and what is left fits in the box again.
            this.follow(true)
          }
        }
      }
    </script>

    <h5 class="card-title">Live Logs</h5>

    <div class="card mb-4">
      <div class="card-body">
        <div class="ldl-toolbar">
          <form id="ldl-filters" class="ldl-filters" phx-change="filter" phx-submit="filter">
            <label for="ldl-level">Level</label>
            <select id="ldl-level" name="level" class="custom-select custom-select-sm">
              <option :for={level <- levels()} value={level} selected={level == @level}>
                {level}
              </option>
            </select>
            <input
              type="search"
              name="query"
              value={@query}
              class="form-control form-control-sm"
              placeholder="Filter"
              aria-label="Filter log lines by text"
              autocomplete="off"
              phx-debounce="300"
            />
          </form>

          <div class="ldl-actions">
            <label class="ldl-check">
              <input type="checkbox" checked={@wrap?} phx-click="toggle_wrap" /> Wrap
            </label>
            <button
              type="button"
              class={["btn btn-sm", if(@paused?, do: "btn-primary", else: "btn-secondary")]}
              phx-click="toggle_pause"
            >
              {if @paused?, do: "Resume", else: "Pause"}
            </button>
            <button type="button" class="btn btn-sm btn-secondary" phx-click="clear">Clear</button>
          </div>
        </div>

        <div id="ldl-viewer" class="ldl-viewer" phx-hook=".Follow">
          <div
            id="ldl-box"
            class={["ldl-box", @wrap? && "ldl-wrap"]}
            role="log"
            aria-live="off"
            aria-label="Log lines"
            tabindex="0"
          >
            <div id="ldl-lines" class="ldl-lines" phx-update="stream">
              <div :for={{id, log} <- @streams.logs} id={id} class={"ldl-line ldl-#{log.level}"}>
                <span class="ldl-time" title={iso8601(log.time)}>{time(log.time, @utc?)}</span>
                <span class="ldl-level">[{log.level}]</span>
                <span :if={@show_node?} class="ldl-node">{log.node}</span>
                <span :for={{key, value} <- log.metadata} class="ldl-meta">{key}={value}</span>
                <span class="ldl-message">{log.message}</span>
              </div>
            </div>
            <p :if={@shown == 0} class="ldl-empty">
              {if @buffer == [], do: "Waiting for logs…", else: "No lines match the filters."}
            </p>
          </div>
          <%!-- The button is shown and hidden by the hook, so patches must leave it alone. --%>
          <div id="ldl-jump" phx-update="ignore">
            <button type="button" class="ldl-jump btn btn-sm btn-primary" hidden>
              Jump to latest
            </button>
          </div>
        </div>

        <div class="ldl-status">
          <span>{@shown} {if @shown == 1, do: "line", else: "lines"}</span>
          <span :if={map_size(@servers) > 1} title={@servers |> Map.keys() |> Enum.join(", ")}>
            {map_size(@servers)} nodes
          </span>
          <span
            :if={@dropped > 0}
            class="ldl-attention"
            title="Discarded under load before reaching this page"
          >
            {@dropped} dropped
          </span>
          <span :if={@paused?} class="ldl-attention">Paused, {@skipped} skipped</span>
        </div>
      </div>
    </div>
    """
  end

  defp levels, do: @levels

  defp time(microseconds, utc?) do
    {_date, time} =
      if utc? do
        :calendar.system_time_to_universal_time(microseconds, :microsecond)
      else
        :calendar.system_time_to_local_time(microseconds, :microsecond)
      end

    # A precision of 3 prints milliseconds.
    time |> Time.from_erl!({rem(microseconds, 1_000_000), 3}) |> Time.to_string()
  end

  defp iso8601(microseconds) do
    microseconds |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()
  end
end
