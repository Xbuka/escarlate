defmodule Hugo.Application do
  @moduledoc """
  OTP application entry point for the standalone cavaco app.

  Boots an empty supervisor; core modules land in later SPEC-H73 tasks.
  """

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([], strategy: :one_for_one, name: Hugo.Supervisor)
  end
end
