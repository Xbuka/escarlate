defmodule Grio.Evidence.RunRecord do
  @moduledoc """
  Canonical `run_record/1` builder and fail-closed validator matching
  `lago/schemas/run_record.schema.json`.
  """

  @schema_version "run_record/1"
  @workflows ~w(local ci mac)
  @verdicts ~w(pass fail error)
  @cache_modes ~w(on off)
  @counterfactuals ~w(IMPROVED REGRESSED UNCHANGED CHANGED)
  @record_id_regex ~r/\Arun-[0-9a-f]{7,40}-[0-9]+\z/
  @sha_regex ~r/\A[0-9a-f]{7,40}\z/
  @sha256_regex ~r/\A[0-9a-f]{64}\z/

  @required_keys ~w(
    schema_version record_id repo sha workflow attempt agent provider model
    started_at finished_at cost acceptance verdict artifacts
  )
  @allowed_keys @required_keys ++ ~w(counterfactual cache_mode parent_record_id)
  @cost_required ~w(tokens_in tokens_out usd)
  @cost_allowed @cost_required ++ ~w(cached_tokens reasoning_tokens latency_s)
  @acceptance_keys ~w(command exit_code sha256)
  @artifact_keys ~w(path sha256)

  @type run_record :: %{required(String.t()) => term()}

  @spec build(map()) :: {:ok, run_record()} | {:error, term()}
  def build(params) when is_map(params) do
    sha = fetch(params, :sha)
    attempt = fetch(params, :attempt, 1)
    provider = fetch(params, :provider, "none")

    record_id =
      fetch(params, :record_id) ||
        if(is_binary(sha) and is_integer(attempt),
          do: "run-#{String.slice(sha, 0, 12)}-#{attempt}",
          else: nil
        )

    cost_in = fetch(params, :cost, %{})
    default_usd = if provider in ["capoeira", "none"], do: 0.0, else: nil

    cost =
      %{
        "tokens_in" => fetch(cost_in, :tokens_in, 0),
        "tokens_out" => fetch(cost_in, :tokens_out, 0),
        "usd" => fetch(cost_in, :usd, default_usd)
      }
      |> put_if_present("cached_tokens", fetch(cost_in, :cached_tokens))
      |> put_if_present("reasoning_tokens", fetch(cost_in, :reasoning_tokens))
      |> put_if_present("latency_s", fetch(cost_in, :latency_s))

    acc_in = fetch(params, :acceptance, %{})

    acc_sha256 =
      fetch(acc_in, :sha256) ||
        case fetch(params, :acceptance_output) do
          output when is_binary(output) -> sha256_hex(output)
          _ -> nil
        end

    acceptance = %{
      "command" => fetch(acc_in, :command),
      "exit_code" => fetch(acc_in, :exit_code),
      "sha256" => acc_sha256
    }

    artifacts =
      params
      |> fetch(:artifacts, [])
      |> Enum.map(fn art ->
        %{"path" => fetch(art, :path), "sha256" => fetch(art, :sha256)}
      end)

    %{
      "schema_version" => @schema_version,
      "record_id" => record_id,
      "repo" => fetch(params, :repo),
      "sha" => sha,
      "workflow" => fetch(params, :workflow, "local"),
      "attempt" => attempt,
      "agent" => fetch(params, :agent, "grio"),
      "provider" => provider,
      "model" => fetch(params, :model, "none"),
      "started_at" => fetch(params, :started_at),
      "finished_at" => fetch(params, :finished_at),
      "cost" => cost,
      "acceptance" => acceptance,
      "verdict" => fetch(params, :verdict),
      "artifacts" => artifacts,
      "parent_record_id" => fetch(params, :parent_record_id)
    }
    |> put_if_present("cache_mode", fetch(params, :cache_mode))
    |> put_if_present("counterfactual", fetch(params, :counterfactual))
    |> validate()
  end

  @spec validate(map()) :: {:ok, run_record()} | {:error, term()}
  def validate(record) when is_map(record) do
    keys = Map.keys(record)
    unknown = keys -- @allowed_keys
    missing = @required_keys -- keys

    with true <- unknown == [] || {:error, {:unknown_keys, Enum.sort(unknown)}},
         true <- missing == [] || {:error, {:missing_keys, Enum.sort(missing)}},
         true <- record["schema_version"] == @schema_version || {:error, :invalid_schema_version},
         true <-
           match_regex?(record["record_id"], @record_id_regex) || {:error, :invalid_record_id},
         true <- non_empty_str?(record["repo"]) || {:error, :invalid_repo},
         true <- match_regex?(record["sha"], @sha_regex) || {:error, :invalid_sha},
         true <- record["workflow"] in @workflows || {:error, :invalid_workflow},
         true <-
           (is_integer(record["attempt"]) and record["attempt"] >= 1) ||
             {:error, :invalid_attempt},
         true <- non_empty_str?(record["agent"]) || {:error, :invalid_agent},
         true <- non_empty_str?(record["provider"]) || {:error, :invalid_provider},
         true <- non_empty_str?(record["model"]) || {:error, :invalid_model},
         true <- valid_nullable_dt?(record["started_at"]) || {:error, :invalid_started_at},
         true <- valid_nullable_dt?(record["finished_at"]) || {:error, :invalid_finished_at},
         true <- record["verdict"] in @verdicts || {:error, :invalid_verdict},
         true <-
           valid_optional_enum?(record, "cache_mode", @cache_modes) ||
             {:error, :invalid_cache_mode},
         true <-
           valid_optional_enum?(record, "counterfactual", @counterfactuals) ||
             {:error, :invalid_counterfactual},
         true <-
           valid_nullable_str?(Map.get(record, "parent_record_id")) ||
             {:error, :invalid_parent_record_id},
         :ok <- validate_cost(record["cost"]),
         :ok <- validate_acceptance(record["acceptance"]),
         :ok <- validate_artifacts(record["artifacts"]) do
      {:ok, record}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def validate(_), do: {:error, :invalid_record}

  @spec write_file(run_record(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def write_file(record, path) when is_binary(path) do
    with {:ok, valid} <- validate(record) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(valid) <> "\n")
      {:ok, path}
    end
  end

  @spec sha256_hex(binary()) :: String.t()
  def sha256_hex(data) when is_binary(data) do
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  end

  defp validate_cost(cost) when is_map(cost) do
    unknown = Map.keys(cost) -- @cost_allowed
    missing = @cost_required -- Map.keys(cost)

    cond do
      unknown != [] ->
        {:error, {:unknown_cost_keys, Enum.sort(unknown)}}

      missing != [] ->
        {:error, {:missing_cost_keys, Enum.sort(missing)}}

      not non_neg_int?(cost["tokens_in"]) ->
        {:error, :invalid_tokens_in}

      not non_neg_int?(cost["tokens_out"]) ->
        {:error, :invalid_tokens_out}

      not (is_nil(cost["usd"]) or non_neg_num?(cost["usd"])) ->
        {:error, :invalid_usd}

      Map.has_key?(cost, "cached_tokens") and not non_neg_int?(cost["cached_tokens"]) ->
        {:error, :invalid_cached_tokens}

      Map.has_key?(cost, "reasoning_tokens") and not non_neg_int?(cost["reasoning_tokens"]) ->
        {:error, :invalid_reasoning_tokens}

      Map.has_key?(cost, "latency_s") and not non_neg_num?(cost["latency_s"]) ->
        {:error, :invalid_latency_s}

      true ->
        :ok
    end
  end

  defp validate_cost(_), do: {:error, :invalid_cost}

  defp validate_acceptance(acc) when is_map(acc) do
    keys = Map.keys(acc)

    cond do
      keys -- @acceptance_keys != [] -> {:error, :unknown_acceptance_keys}
      @acceptance_keys -- keys != [] -> {:error, :missing_acceptance_keys}
      not non_empty_str?(acc["command"]) -> {:error, :invalid_acceptance_command}
      not is_integer(acc["exit_code"]) -> {:error, :invalid_acceptance_exit_code}
      not match_regex?(acc["sha256"], @sha256_regex) -> {:error, :invalid_acceptance_sha256}
      true -> :ok
    end
  end

  defp validate_acceptance(_), do: {:error, :invalid_acceptance}

  defp validate_artifacts(list) when is_list(list) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      cond do
        not is_map(item) ->
          {:halt, {:error, :invalid_artifact}}

        Map.keys(item) -- @artifact_keys != [] ->
          {:halt, {:error, :unknown_artifact_keys}}

        @artifact_keys -- Map.keys(item) != [] ->
          {:halt, {:error, :missing_artifact_keys}}

        not non_empty_str?(item["path"]) ->
          {:halt, {:error, :invalid_artifact_path}}

        not match_regex?(item["sha256"], @sha256_regex) ->
          {:halt, {:error, :invalid_artifact_sha256}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp validate_artifacts(_), do: {:error, :invalid_artifacts}

  defp fetch(map, key, default \\ nil) do
    str_key = Atom.to_string(key)

    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      true -> default
    end
  end

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)
  defp non_empty_str?(v), do: is_binary(v) and byte_size(String.trim(v)) > 0
  defp valid_nullable_str?(nil), do: true
  defp valid_nullable_str?(v), do: is_binary(v)
  defp non_neg_int?(v), do: is_integer(v) and v >= 0
  defp non_neg_num?(v), do: is_number(v) and v >= 0
  defp match_regex?(v, regex), do: is_binary(v) and Regex.match?(regex, v)

  defp valid_nullable_dt?(nil), do: true
  defp valid_nullable_dt?(v) when is_binary(v), do: match?({:ok, _, _}, DateTime.from_iso8601(v))
  defp valid_nullable_dt?(_), do: false

  defp valid_optional_enum?(map, key, allowed) do
    if Map.has_key?(map, key), do: Map.get(map, key) in allowed, else: true
  end
end
