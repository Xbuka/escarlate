defmodule Grio.Lease.Adapters.MemoryAdapter do
  @moduledoc """
  Atomic Agent-backed in-memory adapter for `Grio.Lease.Port`.

  Serializes concurrent claim/renew/release/expire operations in a single
  process so tests exercise genuine single-winner contention offline.
  """

  @behaviour Grio.Lease.Port

  alias Grio.Lease.Contract

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)
    agent_opts = if name, do: [name: name], else: []
    Agent.start_link(fn -> %{} end, agent_opts)
  end

  @impl true
  def fetch_state(repo, issue_number, opts \\ []) do
    agent = Keyword.fetch!(opts, :agent)

    case Agent.get(agent, &Map.get(&1, {repo, issue_number})) do
      nil -> Contract.new_ready(repo, issue_number)
      lease -> {:ok, lease}
    end
  end

  @impl true
  def apply_claim(lease, opts \\ []) do
    agent = Keyword.fetch!(opts, :agent)
    now = clock(opts).()
    key = {lease["repo"], lease["issue_number"]}

    Agent.get_and_update(agent, fn state ->
      case Map.get(state, key) do
        %{"state" => "blocked"} ->
          {{:error, :lease_blocked}, state}

        %{"state" => "claimed"} = current ->
          if Contract.expired?(current, now) or
               current["concurrency_token"] == lease["concurrency_token"] do
            {{:ok, lease}, Map.put(state, key, lease)}
          else
            {{:error, :already_claimed}, state}
          end

        _ ->
          {{:ok, lease}, Map.put(state, key, lease)}
      end
    end)
  end

  @impl true
  def apply_heartbeat(lease, opts \\ []) do
    put_lease(lease, opts)
  end

  @impl true
  def apply_release(lease, opts \\ []) do
    put_lease(lease, opts)
  end

  @impl true
  def apply_expire(lease, opts \\ []) do
    put_lease(lease, opts)
  end

  defp put_lease(lease, opts) do
    agent = Keyword.fetch!(opts, :agent)
    key = {lease["repo"], lease["issue_number"]}
    Agent.update(agent, &Map.put(&1, key, lease))
    {:ok, lease}
  end

  defp clock(opts), do: Keyword.get(opts, :clock, &DateTime.utc_now/0)
end
