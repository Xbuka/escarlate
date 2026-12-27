defmodule Grio.Application do
  @moduledoc """
  Grio application with supervision tree.
  Vertical slices add their own children under `lib/grio/<slice>/`.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Grio.State.Redactor,
      {Grio.State.EventLog, redactor_name: Grio.State.Redactor},
      Grio.Extensions,
      {Grio.Tasks.Supervisor, event_log: Grio.State.EventLog}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Grio.Supervisor)
  end
end
