defmodule Grio.Lease do
  @moduledoc """
  Durable Plane 2 lease facade combining `Grio.Lease.Contract`, a swappable
  `Grio.Lease.Port` adapter, and optimistic-concurrency SQLite WAL persistence
  via `Grio.State.EventLog`.
  """

  alias Grio.Lease.Contract
  alias Grio.State.EventLog

  @lease_events ~w(lease.claimed lease.renewed lease.released lease.expired lease.blocked)

  @spec stream_id(String.t(), pos_integer()) :: String.t()
  def stream_id(repo, issue_number), do: "lease:#{repo}##{issue_number}"

  @spec rebuild([map()]) :: {:ok, Contract.lease()} | {:error, :not_found}
  def rebuild(events) when is_list(events) do
    events
    |> Enum.filter(&(&1.type in @lease_events))
    |> List.last()
    |> case do
      nil -> {:error, :not_found}
      event -> Contract.validate(event.payload)
    end
  end

  @spec status(String.t(), pos_integer(), keyword()) ::
          {:ok, Contract.lease()} | {:error, :not_found | term()}
  def status(repo, issue_number, opts \\ []) do
    event_log = Keyword.get(opts, :event_log, EventLog)

    case EventLog.read_stream(stream_id(repo, issue_number), event_log) do
      {:ok, events} -> rebuild(events)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec claim(map(), keyword()) :: {:ok, Contract.lease()} | {:error, term()}
  def claim(params, opts \\ []) when is_map(params) do
    with {:ok, repo, issue_number} <- target(params),
         {:ok, version, current} <- load_current(repo, issue_number, opts),
         {:ok, claimed} <- Contract.claim(current, params, now(opts)),
         {:ok, applied} <- maybe_adapter(:apply_claim, claimed, opts),
         {:ok, _event} <-
           append_event(
             repo,
             issue_number,
             version,
             "lease.claimed",
             applied,
             opts,
             :already_claimed
           ) do
      {:ok, applied}
    end
  end

  @spec renew(map(), keyword()) :: {:ok, Contract.lease()} | {:error, term()}
  def renew(params, opts \\ []) when is_map(params) do
    with {:ok, repo, issue_number} <- target(params),
         {:ok, version, current} <- load_existing(repo, issue_number, opts),
         {:ok, renewed} <- Contract.renew(current, params, now(opts)),
         {:ok, applied} <- maybe_adapter(:apply_heartbeat, renewed, opts),
         {:ok, _event} <-
           append_event(
             repo,
             issue_number,
             version,
             "lease.renewed",
             applied,
             opts,
             :version_conflict
           ) do
      {:ok, applied}
    end
  end

  @spec release(map(), keyword()) :: {:ok, Contract.lease()} | {:error, term()}
  def release(params, opts \\ []) when is_map(params) do
    with {:ok, repo, issue_number} <- target(params),
         {:ok, version, current} <- load_existing(repo, issue_number, opts),
         {:ok, released} <- Contract.release(current, params, now(opts)),
         {:ok, applied} <- maybe_adapter(:apply_release, released, opts),
         {:ok, _event} <-
           append_event(
             repo,
             issue_number,
             version,
             "lease.released",
             applied,
             opts,
             :version_conflict
           ) do
      {:ok, applied}
    end
  end

  @spec expire(map(), keyword()) :: {:ok, Contract.lease()} | {:error, term()}
  def expire(params, opts \\ []) when is_map(params) do
    with {:ok, repo, issue_number} <- target(params),
         {:ok, version, current} <- load_existing(repo, issue_number, opts),
         {:ok, expired} <- Contract.expire(current, now(opts)),
         {:ok, applied} <- maybe_adapter(:apply_expire, expired, opts),
         {:ok, _event} <-
           append_event(
             repo,
             issue_number,
             version,
             "lease.expired",
             applied,
             opts,
             :version_conflict
           ) do
      {:ok, applied}
    end
  end

  defp load_current(repo, issue_number, opts) do
    event_log = Keyword.get(opts, :event_log, EventLog)
    sid = stream_id(repo, issue_number)

    with {:ok, events} <- EventLog.read_stream(sid, event_log) do
      case rebuild(events) do
        {:ok, lease} ->
          {:ok, length(events), lease}

        {:error, :not_found} ->
          case fetch_initial(repo, issue_number, opts) do
            {:ok, initial} -> {:ok, length(events), initial}
            {:error, reason} -> {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp load_existing(repo, issue_number, opts) do
    event_log = Keyword.get(opts, :event_log, EventLog)
    sid = stream_id(repo, issue_number)

    with {:ok, events} <- EventLog.read_stream(sid, event_log),
         {:ok, lease} <- rebuild(events) do
      {:ok, length(events), lease}
    end
  end

  defp fetch_initial(repo, issue_number, opts) do
    case Keyword.get(opts, :adapter) do
      nil ->
        Contract.new_ready(repo, issue_number)

      adapter ->
        adapter.fetch_state(repo, issue_number, adapter_opts(opts))
    end
  end

  defp maybe_adapter(fun, lease, opts) do
    case Keyword.get(opts, :adapter) do
      nil -> {:ok, lease}
      adapter -> apply(adapter, fun, [lease, adapter_opts(opts)])
    end
  end

  defp adapter_opts(opts) do
    opts
    |> Keyword.get(:adapter_opts, [])
    |> Keyword.put_new(:clock, Keyword.get(opts, :clock, &DateTime.utc_now/0))
  end

  defp append_event(repo, issue_number, version, type, payload, opts, conflict_error) do
    event_log = Keyword.get(opts, :event_log, EventLog)

    meta = %{
      actor: Keyword.get(opts, :actor, payload["owner"] || "grio"),
      trace_id: extract_trace_id(payload["traceparent"])
    }

    case EventLog.append(stream_id(repo, issue_number), version, type, payload, meta, event_log) do
      {:ok, event} -> {:ok, event}
      {:error, :version_conflict} -> {:error, conflict_error}
      {:error, reason} -> {:error, reason}
    end
  end

  defp extract_trace_id(nil), do: nil

  defp extract_trace_id(tp) do
    case Hugo.Trace.parse_traceparent(tp) do
      {:ok, %{trace_id: tid}} -> tid
      _ -> nil
    end
  end

  defp target(params) do
    repo = Map.get(params, :repo) || Map.get(params, "repo")
    issue_number = Map.get(params, :issue_number) || Map.get(params, "issue_number")

    cond do
      not is_binary(repo) -> {:error, :invalid_repo}
      not (is_integer(issue_number) and issue_number >= 1) -> {:error, :invalid_issue_number}
      true -> {:ok, repo, issue_number}
    end
  end

  defp now(opts) do
    case Keyword.get(opts, :clock) do
      nil -> DateTime.utc_now()
      fun when is_function(fun, 0) -> fun.()
    end
  end
end
