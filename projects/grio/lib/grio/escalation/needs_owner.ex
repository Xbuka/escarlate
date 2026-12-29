defmodule Grio.Escalation.NeedsOwner do
  @moduledoc """
  Pure Sans-IO `escalation_packet/1` domain module enforcing the `needs-owner`
  label and the 7-day unanswered block rule.
  """

  @schema_version "escalation_packet/1"
  @label "needs-owner"
  @block_after_days 7
  @block_after_seconds @block_after_days * 86_400
  @statuses ~w(open answered_resume answered_close blocked)
  @risks ~w(low medium high critical)

  @required_keys ~w(
    schema_version escalation_id task_id label status question options
    recommendation summary spec_links task_links evidence_hashes diff_refs
    paths_tried risk rollback opened_at deadline block_after_days
  )
  @allowed_keys @required_keys ++ ~w(answered_at answered_by blocked_at traceparent)

  @type packet :: %{required(String.t()) => term()}

  @spec block_after_days() :: pos_integer()
  def block_after_days, do: @block_after_days

  @spec new(map(), DateTime.t()) :: {:ok, packet()} | {:error, term()}
  def new(params, %DateTime{} = now) when is_map(params) do
    opened_iso = iso(now)
    deadline_iso = iso(DateTime.add(now, @block_after_seconds, :second))

    %{
      "schema_version" => @schema_version,
      "escalation_id" => fetch(params, :escalation_id),
      "task_id" => fetch(params, :task_id),
      "label" => @label,
      "status" => "open",
      "question" => fetch(params, :question),
      "options" => fetch(params, :options, ["resume", "close"]),
      "recommendation" => fetch(params, :recommendation),
      "summary" => fetch(params, :summary),
      "spec_links" => fetch(params, :spec_links),
      "task_links" => fetch(params, :task_links),
      "evidence_hashes" => fetch(params, :evidence_hashes),
      "diff_refs" => fetch(params, :diff_refs, []),
      "paths_tried" => fetch(params, :paths_tried),
      "risk" => normalize_risk(fetch(params, :risk)),
      "rollback" => fetch(params, :rollback),
      "opened_at" => opened_iso,
      "deadline" => deadline_iso,
      "block_after_days" => @block_after_days,
      "answered_at" => nil,
      "answered_by" => nil,
      "blocked_at" => nil,
      "traceparent" => fetch(params, :traceparent)
    }
    |> validate()
  end

  @spec validate(map()) :: {:ok, packet()} | {:error, term()}
  def validate(packet) when is_map(packet) do
    keys = Map.keys(packet)
    unknown = keys -- @allowed_keys
    missing = @required_keys -- keys

    with true <- unknown == [] || {:error, {:unknown_keys, Enum.sort(unknown)}},
         true <- missing == [] || {:error, {:missing_keys, Enum.sort(missing)}},
         true <- packet["schema_version"] == @schema_version || {:error, :invalid_schema_version},
         true <- packet["label"] == @label || {:error, :invalid_label},
         true <- packet["block_after_days"] == @block_after_days || {:error, :invalid_block_days},
         true <- packet["status"] in @statuses || {:error, :invalid_status},
         true <- packet["risk"] in @risks || {:error, :invalid_risk},
         true <- non_empty_str?(packet["escalation_id"]) || {:error, :invalid_escalation_id},
         true <- non_empty_str?(packet["task_id"]) || {:error, :invalid_task_id},
         true <- non_empty_str?(packet["question"]) || {:error, :invalid_question},
         true <- non_empty_str?(packet["recommendation"]) || {:error, :invalid_recommendation},
         true <- non_empty_str?(packet["summary"]) || {:error, :invalid_summary},
         true <- non_empty_str?(packet["rollback"]) || {:error, :invalid_rollback},
         true <- valid_str_list?(packet["options"], 2) || {:error, :invalid_options},
         true <- valid_spec_links?(packet["spec_links"]) || {:error, :invalid_spec_links},
         true <- valid_str_list?(packet["task_links"], 1) || {:error, :invalid_task_links},
         true <-
           valid_str_list?(packet["evidence_hashes"], 1) || {:error, :invalid_evidence_hashes},
         true <- valid_str_list?(packet["diff_refs"], 0) || {:error, :invalid_diff_refs},
         true <- valid_str_list?(packet["paths_tried"], 1) || {:error, :invalid_paths_tried},
         true <- valid_dt?(packet["opened_at"]) || {:error, :invalid_opened_at},
         true <- valid_dt?(packet["deadline"]) || {:error, :invalid_deadline},
         true <-
           valid_nullable_dt?(Map.get(packet, "answered_at")) || {:error, :invalid_answered_at},
         true <-
           valid_nullable_str?(Map.get(packet, "answered_by")) || {:error, :invalid_answered_by},
         true <-
           valid_nullable_dt?(Map.get(packet, "blocked_at")) || {:error, :invalid_blocked_at},
         true <-
           valid_traceparent?(Map.get(packet, "traceparent")) || {:error, :invalid_traceparent},
         :ok <- validate_state_fields(packet) do
      {:ok, packet}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def validate(_), do: {:error, :invalid_packet}

  @spec due_for_block?(packet(), DateTime.t()) :: boolean()
  def due_for_block?(%{"status" => "open", "opened_at" => opened_at}, %DateTime{} = now) do
    case parse_dt(opened_at) do
      {:ok, dt} -> DateTime.diff(now, dt, :second) >= @block_after_seconds
      :error -> true
    end
  end

  def due_for_block?(_packet, _now), do: false

  @spec mark_blocked(packet(), DateTime.t()) ::
          {:ok, packet()} | {:error, :not_open | :not_due | term()}
  def mark_blocked(packet, %DateTime{} = now) do
    with {:ok, valid} <- validate(packet) do
      cond do
        valid["status"] != "open" ->
          {:error, :not_open}

        not due_for_block?(valid, now) ->
          {:error, :not_due}

        true ->
          valid
          |> Map.put("status", "blocked")
          |> Map.put("blocked_at", iso(now))
          |> validate()
      end
    end
  end

  @spec mark_answered(packet(), String.t(), String.t(), DateTime.t()) ::
          {:ok, packet()} | {:error, :not_open | :invalid_answer | :actor_required | term()}
  def mark_answered(packet, answer, actor, %DateTime{} = now) do
    with {:ok, valid} <- validate(packet) do
      cond do
        valid["status"] != "open" ->
          {:error, :not_open}

        answer not in ["resume", "close"] ->
          {:error, :invalid_answer}

        not non_empty_str?(actor) ->
          {:error, :actor_required}

        true ->
          next_status = if answer == "resume", do: "answered_resume", else: "answered_close"

          valid
          |> Map.put("status", next_status)
          |> Map.put("answered_at", iso(now))
          |> Map.put("answered_by", actor)
          |> validate()
      end
    end
  end

  defp validate_state_fields(%{"status" => "blocked"} = p) do
    if valid_dt?(Map.get(p, "blocked_at")), do: :ok, else: {:error, :blocked_missing_timestamp}
  end

  defp validate_state_fields(%{"status" => status} = p)
       when status in ["answered_resume", "answered_close"] do
    cond do
      not valid_dt?(Map.get(p, "answered_at")) -> {:error, :answered_missing_timestamp}
      not non_empty_str?(Map.get(p, "answered_by")) -> {:error, :answered_missing_actor}
      true -> :ok
    end
  end

  defp validate_state_fields(_packet), do: :ok

  defp fetch(params, key, default \\ nil) do
    str_key = Atom.to_string(key)

    cond do
      Map.has_key?(params, key) -> Map.get(params, key)
      Map.has_key?(params, str_key) -> Map.get(params, str_key)
      true -> default
    end
  end

  defp normalize_risk(risk) when is_atom(risk) and not is_nil(risk), do: Atom.to_string(risk)
  defp normalize_risk(risk), do: risk

  defp non_empty_str?(v), do: is_binary(v) and byte_size(String.trim(v)) > 0
  defp valid_nullable_str?(nil), do: true
  defp valid_nullable_str?(v), do: is_binary(v)

  defp valid_str_list?(list, min_len) when is_list(list) do
    length(list) >= min_len and Enum.all?(list, &non_empty_str?/1)
  end

  defp valid_str_list?(_, _), do: false

  defp valid_spec_links?(list) when is_list(list) and list != [] do
    Enum.all?(list, fn
      s when is_binary(s) -> non_empty_str?(s)
      [a, b] -> non_empty_str?(a) and non_empty_str?(b)
      _ -> false
    end)
  end

  defp valid_spec_links?(_), do: false

  defp valid_dt?(v) when is_binary(v), do: match?({:ok, _}, parse_dt(v))
  defp valid_dt?(_), do: false
  defp valid_nullable_dt?(nil), do: true
  defp valid_nullable_dt?(v), do: valid_dt?(v)

  defp valid_traceparent?(nil), do: true
  defp valid_traceparent?(tp), do: match?({:ok, _}, Hugo.Trace.parse_traceparent(tp))

  defp parse_dt(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  defp iso(%DateTime{} = dt) do
    dt |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end
end
