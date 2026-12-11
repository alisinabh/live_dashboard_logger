defmodule LiveDashboardLogger.Log do
  @moduledoc false

  # A single log line, already formatted on the node that produced it.
  #
  # `time` is the event's system time in microseconds. `metadata` only holds
  # the keys the viewers asked for, with values already converted to strings.
  # `id` is left `nil` by the handler; the page assigns it on arrival.

  defstruct [:id, :level, :message, :time, :node, metadata: []]

  @type t :: %__MODULE__{
          id: term(),
          level: Logger.level(),
          message: String.t(),
          time: integer(),
          node: node(),
          metadata: [{atom(), String.t()}]
        }
end
