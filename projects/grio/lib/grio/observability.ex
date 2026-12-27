defmodule Grio.Observability do
  @moduledoc "Grio observability (events, redaction, trace IDs)."

  @spec emit(map()) :: :ok
  def emit(event) when is_map(event) do
    _ = event
    :ok
  end
end
