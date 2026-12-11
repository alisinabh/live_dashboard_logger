defmodule LiveDashboardLogger.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([LiveDashboardLogger.Server],
      strategy: :one_for_one,
      name: LiveDashboardLogger.Supervisor
    )
  end
end
