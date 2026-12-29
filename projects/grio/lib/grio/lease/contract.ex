defmodule Grio.Lease.Contract do
  @moduledoc """
  Pure Sans-IO Plane 2 lease state machine conforming to `plane2_lease/1`.

  All functions take an explicit `now :: DateTime.t()` so transitions and TTL
  expiry checks are deterministic and offline-testable.
  """

  @schema_version "plane2_lease/1"
  @states ~w(ready claimed released expired blocked)
  @required_keys ~w(
    schema_version repo issue_number state owner branch ttl_s
    acquired_at heartbeat_at expires_at attempt concurrency_token traceparent
  )
  @default_ttl_s 1_800
  @min_ttl_s 60
  @max_ttl_s 86_400
  @repo_regex ~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/

  @type lease :: %{required(String.t()) => term()}

  @spec schema_version() :: String.t()
  def schema_version, do: @schema_version

  @spec new_ready(String.t(), pos_integer(), keyword()) :: {:ok, lease()} | {:error, term()}
  def new_ready(repo, issue_number, opts \\ []) do
    ttl_s = Keyword.get(opts, :ttl_s, @default_ttl_s)
    traceparent = Keyword.get(opts, :traceparent)

    %{
      "schema_version" => @schema_version,
      "repo" => repo,
      "issue_number" => issue_number,
      "state" => "ready",
      "owner" => nil,
      "branch" => nil,
      "ttl_s" => ttl_s,
      "acquired_at" => nil,
      "heartbeat_at" => nil,
      "expires_at" => nil,
      "attempt" => 0,
      "concurrency_token" => nil,
      "traceparent" => traceparent
    }
    |> validate()
  end

  @spec validate(map()) :: {:ok, lease()} | {:error, term()}
  def validate(lease) when is_map(lease) do
    keys = Map.keys(lease)
    unknown = keys -- @required_keys
    missing = @required_keys -- keys

    with true <- unknown == [] || {:error, {:unknown_keys, Enum.sort(unknown)}},
         true <- missing == [] || {:error, {:missing_keys, Enum.sort(missing)}},
         true <- lease["schema_version"] == @schema_version || {:error, :invalid_schema_version},
         true <- valid_repo?(lease["repo"]) || {:error, :invalid_repo},
         true <- valid_issue_number?(lease["issue_number"]) || {:error, :invalid_issue_number},
         true <- lease["state"] in @states || {:error, :invalid_state},
         true <- valid_ttl?(lease["ttl_s"]) || {:error, :invalid_ttl_s},
         true <- valid_attempt?(lease["attempt"]) || {:error, :invalid_attempt},
         true <- valid_nullable_str?(lease["owner"]) || {:error, :invalid_owner},
         true <- valid_nullable_str?(lease["branch"]) || {:error, :invalid_branch},
         true <- valid_nullable_str?(lease["concurrency_token"]) || {:error, :invalid_token},
         true <- valid_nullable_dt?(lease["acquired_at"]) || {:error, :invalid_acquired_at},
         true <- valid_nullable_dt?(lease["heartbeat_at"]) || {:error, :invalid_heartbeat_at},
         true <- valid_nullable_dt?(lease["expires_at"]) || {:error, :invalid_expires_at},
         true <- valid_traceparent?(lease["traceparent"]) || {:error, :invalid_traceparent},
         :ok <- validate_claimed(lease) do
      {:ok, lease}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def validate(_), do: {:error, :invalid_lease}

  @spec expired?(lease(), DateTime.t()) :: boolean()
  def expired?(%{"state" => "claimed", "expires_at" => expires_at}, %DateTime{} = now) do
    case parse_dt(expires_at) do
      {:ok, dt} -> DateTime.compare(now, dt) in [:gt, :eq]
      :error -> true
    end
  end

  def expired?(_lease, _now), do: false

  @spec claim(lease(), map(), DateTime.t()) ::
          {:ok, lease()} | {:error, :already_claimed | :lease_blocked | term()}
  def claim(current, params, %DateTime{} = now) when is_map(params) do
    with {:ok, lease} <- validate(current),
         :ok <- check_claimable(lease, now),
         {:ok, owner} <- fetch_non_empty(params, :owner, :invalid_owner),
         {:ok, branch} <- fetch_non_empty(params, :branch, :invalid_branch) do
      ttl_s = fetch_param(params, :ttl_s, lease["ttl_s"])
      token = fetch_param(params, :concurrency_token, generate_token())
      traceparent = fetch_param(params, :traceparent, lease["traceparent"])
      now_iso = iso(now)

      expires_iso =
        if is_integer(ttl_s), do: iso(DateTime.add(now, ttl_s, :second)), else: nil

      %{
        lease
        | "state" => "claimed",
          "owner" => owner,
          "branch" => branch,
          "ttl_s" => ttl_s,
          "acquired_at" => now_iso,
          "heartbeat_at" => now_iso,
          "expires_at" => expires_iso,
          "attempt" => lease["attempt"] + 1,
          "concurrency_token" => token,
          "traceparent" => traceparent
      }
      |> validate()
    end
  end

  @spec renew(lease(), map(), DateTime.t()) ::
          {:ok, lease()}
          | {:error, :not_claimed | :lease_expired | :owner_mismatch | :token_mismatch | term()}
  def renew(current, params, %DateTime{} = now) when is_map(params) do
    with {:ok, lease} <- validate(current),
         :ok <- require_claimed_holder(lease, params),
         false <- expired?(lease, now) do
      ttl_s = fetch_param(params, :ttl_s, lease["ttl_s"])

      expires_iso =
        if is_integer(ttl_s), do: iso(DateTime.add(now, ttl_s, :second)), else: nil

      %{
        lease
        | "ttl_s" => ttl_s,
          "heartbeat_at" => iso(now),
          "expires_at" => expires_iso
      }
      |> validate()
    else
      true -> {:error, :lease_expired}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec release(lease(), map(), DateTime.t()) ::
          {:ok, lease()} | {:error, :not_claimed | :owner_mismatch | :token_mismatch | term()}
  def release(current, params, %DateTime{} = now) when is_map(params) do
    with {:ok, lease} <- validate(current),
         :ok <- require_claimed_holder(lease, params) do
      %{
        lease
        | "state" => "released",
          "heartbeat_at" => iso(now),
          "expires_at" => nil,
          "concurrency_token" => nil
      }
      |> validate()
    end
  end

  @spec expire(lease(), DateTime.t()) ::
          {:ok, lease()} | {:error, :not_claimed | :not_expired | term()}
  def expire(current, %DateTime{} = now) do
    with {:ok, lease} <- validate(current),
         true <- lease["state"] == "claimed" || {:error, :not_claimed},
         true <- expired?(lease, now) || {:error, :not_expired} do
      %{
        lease
        | "state" => "expired",
          "heartbeat_at" => iso(now),
          "expires_at" => nil,
          "concurrency_token" => nil
      }
      |> validate()
    end
  end

  @spec block(lease(), DateTime.t()) :: {:ok, lease()} | {:error, term()}
  def block(current, %DateTime{} = now) do
    with {:ok, lease} <- validate(current) do
      %{
        lease
        | "state" => "blocked",
          "heartbeat_at" => iso(now),
          "expires_at" => nil,
          "concurrency_token" => nil
      }
      |> validate()
    end
  end

  defp check_claimable(%{"state" => "blocked"}, _now), do: {:error, :lease_blocked}

  defp check_claimable(%{"state" => "claimed"} = lease, now) do
    if expired?(lease, now), do: :ok, else: {:error, :already_claimed}
  end

  defp check_claimable(%{"state" => state}, _now) when state in ["ready", "released", "expired"],
    do: :ok

  defp require_claimed_holder(%{"state" => state}, _params) when state != "claimed",
    do: {:error, :not_claimed}

  defp require_claimed_holder(lease, params) do
    owner = fetch_param(params, :owner, nil)
    token = fetch_param(params, :concurrency_token, nil)

    cond do
      owner != lease["owner"] -> {:error, :owner_mismatch}
      token != lease["concurrency_token"] -> {:error, :token_mismatch}
      true -> :ok
    end
  end

  defp validate_claimed(%{"state" => "claimed"} = lease) do
    cond do
      not non_empty_str?(lease["owner"]) ->
        {:error, :claimed_missing_owner}

      not non_empty_str?(lease["branch"]) ->
        {:error, :claimed_missing_branch}

      not non_empty_str?(lease["acquired_at"]) ->
        {:error, :claimed_missing_acquired_at}

      not non_empty_str?(lease["expires_at"]) ->
        {:error, :claimed_missing_expires_at}

      not non_empty_str?(lease["concurrency_token"]) ->
        {:error, :claimed_missing_token}

      not (is_integer(lease["attempt"]) and lease["attempt"] >= 1) ->
        {:error, :claimed_attempt_zero}

      true ->
        :ok
    end
  end

  defp validate_claimed(_lease), do: :ok

  defp valid_repo?(repo), do: is_binary(repo) and Regex.match?(@repo_regex, repo)
  defp valid_issue_number?(n), do: is_integer(n) and n >= 1
  defp valid_ttl?(ttl), do: is_integer(ttl) and ttl >= @min_ttl_s and ttl <= @max_ttl_s
  defp valid_attempt?(a), do: is_integer(a) and a >= 0
  defp valid_nullable_str?(nil), do: true
  defp valid_nullable_str?(v), do: is_binary(v)
  defp non_empty_str?(v), do: is_binary(v) and byte_size(String.trim(v)) > 0

  defp valid_nullable_dt?(nil), do: true
  defp valid_nullable_dt?(v) when is_binary(v), do: match?({:ok, _}, parse_dt(v))
  defp valid_nullable_dt?(_), do: false

  defp valid_traceparent?(nil), do: true
  defp valid_traceparent?(tp), do: match?({:ok, _}, Hugo.Trace.parse_traceparent(tp))

  defp parse_dt(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_dt(_), do: :error

  defp fetch_non_empty(params, key, err) do
    case fetch_param(params, key, nil) do
      v when is_binary(v) ->
        if String.trim(v) == "", do: {:error, err}, else: {:ok, v}

      _ ->
        {:error, err}
    end
  end

  defp fetch_param(params, key, default) do
    str_key = Atom.to_string(key)

    cond do
      Map.has_key?(params, key) -> Map.get(params, key)
      Map.has_key?(params, str_key) -> Map.get(params, str_key)
      true -> default
    end
  end

  defp iso(%DateTime{} = dt) do
    dt |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  defp generate_token do
    "tok-" <> (:crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower))
  end
end
