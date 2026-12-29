defmodule Hugo.Trace do
  @moduledoc "W3C traceparent parse/generate and span struct."

  @zero_trace_id String.duplicate("0", 32)
  @zero_span_id String.duplicate("0", 16)

  @spec new_trace_id() :: String.t()
  def new_trace_id do
    16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  @spec new_span_id() :: String.t()
  def new_span_id do
    8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  @spec generate_traceparent(String.t(), String.t()) :: String.t()
  def generate_traceparent(trace_id, span_id) do
    "00-#{trace_id}-#{span_id}-01"
  end

  @doc "Generates a fresh valid W3C traceparent header value."
  @spec new_traceparent() :: String.t()
  def new_traceparent do
    generate_traceparent(new_trace_id(), new_span_id())
  end

  @doc """
  Returns `{traceparent, trace_id}`, reusing a valid W3C `traceparent` or
  generating a new one when `nil` or malformed.
  """
  @spec ensure_traceparent(String.t() | nil) :: {String.t(), String.t()}
  def ensure_traceparent(tp) do
    case parse_traceparent(tp) do
      {:ok, %{trace_id: trace_id}} ->
        {tp, trace_id}

      {:error, :invalid_traceparent} ->
        tid = new_trace_id()
        {generate_traceparent(tid, new_span_id()), tid}
    end
  end

  @spec parse_traceparent(term()) ::
          {:ok,
           %{version: String.t(), trace_id: String.t(), span_id: String.t(), flags: String.t()}}
          | {:error, :invalid_traceparent}
  def parse_traceparent(tp) when is_binary(tp) do
    case String.split(tp, "-") do
      ["00", trace_id, span_id, flags] ->
        if lower_hex?(trace_id, 32) and trace_id != @zero_trace_id and
             lower_hex?(span_id, 16) and span_id != @zero_span_id and
             lower_hex?(flags, 2) do
          {:ok, %{version: "00", trace_id: trace_id, span_id: span_id, flags: flags}}
        else
          {:error, :invalid_traceparent}
        end

      _ ->
        {:error, :invalid_traceparent}
    end
  end

  def parse_traceparent(_), do: {:error, :invalid_traceparent}

  @spec span(map()) :: map()
  def span(attrs) when is_map(attrs) do
    %{
      trace_id: Map.get(attrs, :trace_id) || Map.get(attrs, "trace_id") || new_trace_id(),
      span_id: Map.get(attrs, :span_id) || Map.get(attrs, "span_id") || new_span_id(),
      parent: Map.get(attrs, :parent) || Map.get(attrs, "parent"),
      name: Map.get(attrs, :name) || Map.get(attrs, "name"),
      status: Map.get(attrs, :status) || Map.get(attrs, "status") || :ok,
      start: Map.get(attrs, :start) || System.system_time(:millisecond),
      attributes: Map.get(attrs, :attributes) || %{}
    }
  end

  defp lower_hex?(value, len) do
    byte_size(value) == len and Regex.match?(~r/\A[0-9a-f]+\z/, value)
  end
end
