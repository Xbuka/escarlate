defmodule Grio.Tasks.RetryLoop do
  @moduledoc """
  Real 3-attempt escalating retry loop with structured feedback injection,
  single-trace W3C `traceparent` propagation, automatic `needs-owner`
  escalation (7-day block rule), and hard-off L4 refusal.
  """

  alias Grio.Escalation.Queue
  alias Grio.State.EventLog
  alias Grio.Tasks.Policy

  @max_allowed_attempts 3

  @type tier_info :: %{
          attempt: pos_integer(),
          tier: :unit_lint | :integration_ratchet | :e2e_contract,
          label: String.t(),
          checks: [atom()]
        }

  @spec tier_for_attempt(pos_integer()) :: tier_info()
  def tier_for_attempt(1) do
    %{attempt: 1, tier: :unit_lint, label: "unit/lint", checks: [:format, :compile, :unit]}
  end

  def tier_for_attempt(2) do
    %{
      attempt: 2,
      tier: :integration_ratchet,
      label: "integration/ratchet",
      checks: [:integration, :ratchet]
    }
  end

  def tier_for_attempt(3) do
    %{attempt: 3, tier: :e2e_contract, label: "e2e/contract", checks: [:e2e, :contract]}
  end

  @spec build_feedback_prompt(String.t(), [map()]) :: String.t()
  def build_feedback_prompt(base_prompt, []), do: base_prompt

  def build_feedback_prompt(base_prompt, history) when is_list(history) do
    lines =
      Enum.map(history, fn entry ->
        diags =
          entry
          |> Map.get(:diagnostics, [])
          |> Enum.map(&"  - #{&1}")
          |> Enum.join("\n")

        header =
          "- Attempt #{entry.attempt} (#{entry.tier}, stage=#{entry.stage}, exit_code=#{entry.exit_code}): #{entry.summary}"

        if diags == "", do: header, else: header <> "\n" <> diags
      end)

    base_prompt <> "\n\n## Prior Attempt Diagnostics\n" <> Enum.join(lines, "\n")
  end

  @spec run(String.t(), atom() | pid(), keyword()) ::
          {:ok, map()} | {:escalated, map()} | {:error, term()}
  def run(task_id, event_log, opts) when is_binary(task_id) and is_list(opts) do
    risk_class = Keyword.get(opts, :risk_class, :low)
    autonomy_opt = Keyword.get(opts, :autonomy)
    max_attempts = Keyword.get(opts, :max_attempts, @max_allowed_attempts)
    approved_by = Keyword.get(opts, :approved_by)

    cond do
      autonomy_opt == :l4 or Policy.autonomy(risk_class, opts) == {:error, :L4_HARD_OFF} ->
        {:error, :L4_HARD_OFF}

      not (is_integer(max_attempts) and max_attempts in 1..@max_allowed_attempts) ->
        {:error, :invalid_max_attempts}

      true ->
        raw_tp = Keyword.get(opts, :traceparent) || System.get_env("TRACEPARENT")
        {traceparent, trace_id} = Hugo.Trace.ensure_traceparent(raw_tp)

        if risk_class in [:high, :critical] and is_nil(approved_by) do
          escalate(
            task_id,
            event_log,
            :approval_required,
            0,
            [],
            traceparent,
            trace_id,
            opts
          )
        else
          execute_loop(task_id, event_log, max_attempts, traceparent, trace_id, opts)
        end
    end
  end

  defp execute_loop(task_id, event_log, max_attempts, traceparent, trace_id, opts) do
    worker_fun = Keyword.fetch!(opts, :worker_fun)

    verify_fun =
      Keyword.get(opts, :verify_fun, fn _tier, _work, _ctx -> {:ok, %{verdict: "PASS"}} end)

    base_prompt = Keyword.get(opts, :prompt, "")
    actor = Keyword.get(opts, :actor, "grio")
    meta = %{actor: actor, trace_id: trace_id}

    outcome =
      Enum.reduce_while(1..max_attempts, {:failed, []}, fn attempt, {:failed, history} ->
        tier_info = tier_for_attempt(attempt)

        append_task_event(
          event_log,
          task_id,
          "attempt.started",
          %{attempt: attempt, tier: tier_info.label, traceparent: traceparent},
          meta
        )

        append_task_event(event_log, task_id, "TaskAttemptIncremented", %{increment: 1}, meta)

        attempt_ctx = %{
          task_id: task_id,
          attempt: attempt,
          tier: tier_info.tier,
          tier_label: tier_info.label,
          checks: tier_info.checks,
          prompt: build_feedback_prompt(base_prompt, history),
          feedback_history: history,
          traceparent: traceparent,
          trace_id: trace_id
        }

        case run_stage(:worker, fn -> worker_fun.(attempt_ctx) end) do
          {:ok, work_result} ->
            case run_stage(:verify, fn -> verify_fun.(tier_info, work_result, attempt_ctx) end) do
              {:ok, verify_receipt} ->
                append_task_event(
                  event_log,
                  task_id,
                  "attempt.finished",
                  %{attempt: attempt, tier: tier_info.label, verdict: "pass"},
                  meta
                )

                {:halt,
                 {:ok,
                  %{
                    status: :passed,
                    attempts: attempt,
                    tier: tier_info.tier,
                    traceparent: traceparent,
                    trace_id: trace_id,
                    work: work_result,
                    verify: verify_receipt,
                    history: history
                  }}}

              {:error, failure} ->
                entry = normalize_failure(attempt, tier_info.label, :verify, failure)

                append_task_event(
                  event_log,
                  task_id,
                  "attempt.finished",
                  %{
                    attempt: attempt,
                    tier: tier_info.label,
                    verdict: "fail",
                    error: entry.summary
                  },
                  meta
                )

                {:cont, {:failed, history ++ [entry]}}
            end

          {:error, failure} ->
            entry = normalize_failure(attempt, tier_info.label, :worker, failure)

            append_task_event(
              event_log,
              task_id,
              "attempt.finished",
              %{attempt: attempt, tier: tier_info.label, verdict: "fail", error: entry.summary},
              meta
            )

            {:cont, {:failed, history ++ [entry]}}
        end
      end)

    case outcome do
      {:ok, result} ->
        {:ok, result}

      {:failed, history} ->
        escalate(
          task_id,
          event_log,
          :attempts_exhausted,
          max_attempts,
          history,
          traceparent,
          trace_id,
          opts
        )
    end
  end

  defp escalate(task_id, event_log, reason, attempts, history, traceparent, trace_id, opts) do
    actor = Keyword.get(opts, :actor, "grio")
    risk_class = Keyword.get(opts, :risk_class, :low)
    clock = Keyword.get(opts, :clock, &DateTime.utc_now/0)
    spec_id = Keyword.get(opts, :spec_id, "ESC-S-007")
    meta = %{actor: actor, trace_id: trace_id}

    paths_tried =
      case history do
        [] -> ["pre-execution approval check"]
        list -> Enum.map(list, &"attempt #{&1.attempt} (#{&1.tier}): #{&1.summary}")
      end

    question =
      case reason do
        :approval_required ->
          "Task #{task_id} (#{risk_class}) requires owner approval before execution. Resume or close?"

        :attempts_exhausted ->
          "Task #{task_id} exhausted #{attempts} escalating retry attempt(s). Resume or close?"
      end

    packet_params = %{
      question: question,
      options: ["resume", "close"],
      recommendation: "close",
      summary: "Escalated (#{reason}) after #{attempts} attempt(s) on trace #{trace_id}.",
      spec_links: [[spec_id, "AC-1"]],
      task_links: [task_id],
      evidence_hashes: ["trace:#{trace_id}"],
      diff_refs: [],
      paths_tried: paths_tried,
      risk: risk_class,
      rollback: "No changes merged to main.",
      traceparent: traceparent
    }

    with {:ok, esc_id, packet} <-
           Queue.open_needs_owner(event_log, task_id, packet_params, meta, clock: clock) do
      append_task_event(
        event_log,
        task_id,
        "task.escalation_requested",
        %{task_id: task_id, escalation_id: esc_id, reason: to_string(reason), attempts: attempts},
        meta
      )

      {:escalated,
       %{
         reason: reason,
         escalation_id: esc_id,
         packet: packet,
         attempts: attempts,
         traceparent: traceparent,
         trace_id: trace_id,
         history: history
       }}
    end
  end

  defp run_stage(_stage, fun) do
    case fun.() do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
      other -> {:ok, other}
    end
  rescue
    e -> {:error, %{summary: Exception.message(e), diagnostics: [], exit_code: 1}}
  catch
    kind, reason ->
      {:error, %{summary: "#{kind}: #{inspect(reason)}", diagnostics: [], exit_code: 1}}
  end

  defp normalize_failure(attempt, tier_label, stage, failure) when is_map(failure) do
    summary =
      (Map.get(failure, :summary) || Map.get(failure, "summary") || inspect(failure))
      |> to_string()
      |> String.slice(0, 500)

    diagnostics =
      (Map.get(failure, :diagnostics) || Map.get(failure, "diagnostics") || [])
      |> List.wrap()
      |> Enum.map(&to_string/1)

    exit_code = Map.get(failure, :exit_code) || Map.get(failure, "exit_code") || 1

    %{
      attempt: attempt,
      tier: tier_label,
      stage: stage,
      summary: summary,
      diagnostics: diagnostics,
      exit_code: exit_code
    }
  end

  defp normalize_failure(attempt, tier_label, stage, failure) do
    %{
      attempt: attempt,
      tier: tier_label,
      stage: stage,
      summary: failure |> to_string() |> String.slice(0, 500),
      diagnostics: [],
      exit_code: 1
    }
  end

  defp append_task_event(event_log, task_id, type, payload, meta) do
    stream_id = "task:" <> task_id

    case EventLog.read_stream(stream_id, event_log) do
      {:ok, events} ->
        EventLog.append(stream_id, length(events), type, payload, meta, event_log)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
