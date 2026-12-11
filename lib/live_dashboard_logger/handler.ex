defmodule LiveDashboardLogger.Handler do
  @moduledoc false

  # The `:logger` handler. `log/2` runs in the process that logs, so it only
  # formats the line and hands it to `LiveDashboardLogger.Server`. When the
  # server is behind, the line is counted as dropped instead of queued.

  alias LiveDashboardLogger.Log

  @max_metadata_length 256

  # `:logger` removes a handler that raises, which would leave the server
  # believing it is still installed. So nothing gets out of here: an event that
  # can not be handled is skipped.
  def log(event, handler_config) do
    do_log(event, handler_config)
  catch
    _, _ -> :ok
  end

  # Subscribers that asked not to see their own lines.
  defp do_log(%{meta: %{pid: pid}}, %{config: %{excluded: excluded}})
       when is_map_key(excluded, pid) do
    :ok
  end

  defp do_log(%{level: level, meta: meta} = event, %{config: config}) do
    %{server: server, counter: counter, max_queue: max_queue} = config

    case Process.info(server, :message_queue_len) do
      {:message_queue_len, length} when length < max_queue ->
        log = %Log{
          level: level,
          message: message(event, config.formatter),
          time: time(meta),
          node: node(),
          metadata: metadata(meta, config.metadata)
        }

        send(server, {:log, log})

      _ ->
        :atomics.add(counter, 1, 1)
    end

    :ok
  end

  defp message(event, {formatter, formatter_config}) do
    case :unicode.characters_to_binary(formatter.format(event, formatter_config)) do
      binary when is_binary(binary) -> binary
      _ -> inspect(event.msg)
    end
  rescue
    _ -> inspect(event.msg)
  catch
    _, _ -> inspect(event.msg)
  end

  defp time(%{time: time}) when is_integer(time), do: time
  defp time(_meta), do: System.os_time(:microsecond)

  defp metadata(meta, keys) do
    for key <- keys, {:ok, value} <- [Map.fetch(meta, key)], do: {key, to_text(value)}
  end

  defp to_text(value) when is_binary(value) do
    if String.valid?(value), do: shorten(value), else: shorten(inspect(value))
  end

  defp to_text(value) when is_atom(value) or is_number(value), do: shorten(to_string(value))
  defp to_text(value), do: shorten(inspect(value, limit: 20, printable_limit: 200))

  # Only looks at the start of the text, however long it is: this runs in the
  # logging process.
  defp shorten(text) when byte_size(text) <= @max_metadata_length, do: text

  defp shorten(text) do
    short = String.slice(text, 0, @max_metadata_length)
    if byte_size(short) == byte_size(text), do: text, else: short <> "…"
  end
end
