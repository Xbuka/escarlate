defmodule Grio.Cycle.Runner do
  @moduledoc """
  End-to-end autonomous ADLC cycle orchestrator composing:

    1. Hard-off L4 refusal before touching any external state.
    2. Atomic Plane 2 lease claiming (`Grio.Lease`).
    3. Single W3C `traceparent` generation/propagation (`Hugo.Trace`).
    4. 3-attempt escalating retry loop (`Grio.Tasks.RetryLoop`) driving
       open-closed `Hugo.Loop` with `Grio.Agent.Tools`.
    5. Fail-closed calibrated Judge advisory check (`Grio.Pipeline.Judge`).
    6. Canonical `run_record/1` emission (`Grio.Evidence.RunRecord`) with
       accumulated real token usage, latency, and cost.
    7. Lease release (`Grio.Lease.release/2`) and `Grio.Review.PrContract`
       rendering (never auto-merges).
  """

  alias Grio.Evidence.RunRecord
  alias Grio.Lease
  alias Grio.Pipeline.Judge
  alias Grio.Review.PrContract
  alias Grio.State.EventLog
  alias Grio.Tasks.RetryLoop

  @default_model "capoeira/qwen4-mtplx"
  @default_ttl_s 1_800
  @default_max_steps 12
  @default_max_attempts 3
  @default_system_prompt """
  Autonomous coding agent inside a scoped git worktree.
  Complete only the requested task with the smallest clean edit.
  Use read_file to inspect files and edit_file (exact single match) or write_file to change them.
  Never run destructive git commands (restore, checkout, reset).
  Once the requested changes are saved cleanly, reply with a concise plain-text summary and stop.
  """

  @type cycle_result :: {:ok, map()} | {:escalated, map()} | {:error, term()}

  @spec run(map(), keyword()) :: cycle_result()
  def run(params, opts \\ []) when is_map(params) and is_list(opts) do
    cond do
      Keyword.get(opts, :autonomy) == :l4 ->
        {:error, :L4_HARD_OFF}

      true ->
        execute_with_validation(params, opts)
    end
  end

  defp execute_with_validation(params, opts) do
    with {:ok, cfg} <- normalize_params(params, opts) do
      clock = Keyword.get(opts, :clock, &DateTime.utc_now/0)
      event_log = Keyword.get(opts, :event_log, EventLog)
      adapter = Keyword.get(opts, :adapter)
      adapter_opts = Keyword.get(opts, :adapter_opts, [])
      {traceparent, trace_id} = Hugo.Trace.ensure_traceparent(Keyword.get(opts, :traceparent))

      lease_opts =
        [event_log: event_log, clock: clock, actor: cfg.owner]
        |> maybe_put(:adapter, adapter)
        |> maybe_put(:adapter_opts, if(adapter, do: adapter_opts, else: nil))

      claim_params = %{
        repo: cfg.repo,
        issue_number: cfg.issue_number,
        owner: cfg.owner,
        branch: cfg.branch,
        ttl_s: cfg.ttl_s,
        traceparent: traceparent
      }

      case Lease.claim(claim_params, lease_opts) do
        {:ok, claimed_lease} ->
          run_claimed(
            cfg,
            claimed_lease,
            traceparent,
            trace_id,
            event_log,
            lease_opts,
            clock,
            opts
          )

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp run_claimed(cfg, claimed_lease, traceparent, trace_id, event_log, lease_opts, clock, opts) do
    {:ok, acc} =
      Agent.start_link(fn ->
        %{
          tokens_in: 0,
          tokens_out: 0,
          total_tokens: 0,
          tools: [],
          last_command: "verify",
          last_exit_code: 1,
          last_output: "",
          attempts: 0
        }
      end)

    started_at = iso(clock.())
    t0_ms = System.monotonic_time(:millisecond)

    try do
      worker_fun = Keyword.get(opts, :worker_fun) || default_worker_fun(cfg, event_log, acc, opts)
      verify_fun = wrap_verify_fun(Keyword.get(opts, :verify_fun), acc)

      retry_opts =
        [
          risk_class: cfg.risk_class,
          max_attempts: Keyword.get(opts, :max_attempts, @default_max_attempts),
          approved_by: Keyword.get(opts, :approved_by),
          traceparent: traceparent,
          spec_id: cfg.spec_id,
          actor: cfg.owner,
          clock: clock,
          prompt: cfg.prompt,
          worker_fun: worker_fun,
          verify_fun: verify_fun
        ]

      retry_outcome = RetryLoop.run(cfg.task_id, event_log, retry_opts)
      finished_at = iso(clock.())
      latency_s = Float.round(max(System.monotonic_time(:millisecond) - t0_ms, 0) / 1000.0, 3)
      metrics = Agent.get(acc, & &1)

      finalize(
        cfg,
        claimed_lease,
        retry_outcome,
        metrics,
        started_at,
        finished_at,
        latency_s,
        traceparent,
        trace_id,
        lease_opts,
        clock,
        opts
      )
    after
      if Process.alive?(acc), do: Agent.stop(acc)
    end
  end

  defp finalize(
         cfg,
         claimed_lease,
         retry_outcome,
         metrics,
         started_at,
         finished_at,
         latency_s,
         traceparent,
         trace_id,
         lease_opts,
         _clock,
         opts
       ) do
    final_lease = maybe_release_lease(claimed_lease, lease_opts, opts)
    {provider_raw, _api_model} = Hugo.Secrets.split_model(cfg.model)
    provider = provider_raw || "openrouter"
    usd = if provider in ["capoeira", "none"], do: 0.0, else: Keyword.get(opts, :usd, 0.0)

    {verdict, attempt_count, exit_code, acc_cmd, acc_out, judge_summary} =
      case retry_outcome do
        {:ok, res} ->
          cmd = metrics.last_command || "verify"
          out = metrics.last_output || inspect(res.verify)
          {"pass", res.attempts, 0, cmd, out, "RetryLoop passed at attempt #{res.attempts}"}

        {:escalated, esc} ->
          cmd = metrics.last_command || "verify"
          code = if metrics.last_exit_code == 0, do: 1, else: metrics.last_exit_code
          out = metrics.last_output || "escalated: #{esc.reason}"

          {"fail", max(esc.attempts, 1), code, cmd, out,
           "Escalated (#{esc.reason}) after #{esc.attempts} attempt(s)"}

        {:error, reason} ->
          {"error", max(metrics.attempts, 1), 1, metrics.last_command || "verify",
           inspect(reason), "Cycle error: #{inspect(reason)}"}
      end

    parent_record_id =
      if attempt_count > 1 do
        "run-#{String.slice(cfg.sha, 0, 12)}-#{attempt_count - 1}"
      else
        nil
      end

    judge_opts =
      Keyword.get(opts, :judge_opts, [])
      |> Keyword.put_new(:author_model, cfg.model)

    judge_res =
      Judge.judge_with_calibration(
        %{
          task_id: cfg.task_id,
          repo: cfg.repo,
          sha: cfg.sha,
          verdict: verdict,
          summary: judge_summary,
          traceparent: traceparent
        },
        judge_opts
      )

    record_params = %{
      repo: cfg.repo,
      sha: cfg.sha,
      workflow: cfg.workflow,
      attempt: attempt_count,
      agent: "grio",
      provider: provider,
      model: cfg.model,
      started_at: started_at,
      finished_at: finished_at,
      cost: %{
        tokens_in: metrics.tokens_in,
        tokens_out: metrics.tokens_out,
        usd: usd,
        latency_s: latency_s
      },
      acceptance: %{
        command: acc_cmd,
        exit_code: exit_code,
        sha256: RunRecord.sha256_hex(acc_out)
      },
      verdict: verdict,
      artifacts: [],
      parent_record_id: parent_record_id
    }

    with {:ok, run_record} <- RunRecord.build(record_params),
         :ok <- maybe_write_record(run_record, Keyword.get(opts, :record_out)) do
      case retry_outcome do
        {:ok, res} ->
          with {:ok, contract_md} <-
                 build_pr_contract(cfg, res, run_record, trace_id, acc_cmd, acc_out) do
            {:ok,
             %{
               status: :ready_for_review,
               lease: final_lease,
               retry: res,
               judge: judge_res,
               run_record: run_record,
               pr_contract: contract_md,
               traceparent: traceparent,
               trace_id: trace_id,
               usage: %{
                 prompt_tokens: metrics.tokens_in,
                 completion_tokens: metrics.tokens_out,
                 total_tokens: metrics.total_tokens
               }
             }}
          end

        {:escalated, esc} ->
          {:escalated,
           %{
             lease: final_lease,
             escalation: esc,
             judge: judge_res,
             run_record: run_record,
             traceparent: traceparent,
             trace_id: trace_id,
             usage: %{
               prompt_tokens: metrics.tokens_in,
               completion_tokens: metrics.tokens_out,
               total_tokens: metrics.total_tokens
             }
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp default_worker_fun(cfg, event_log, acc, opts) do
    system_prompt = Keyword.get(opts, :system_prompt, @default_system_prompt)
    max_steps = Keyword.get(opts, :max_steps, @default_max_steps)

    fn attempt_ctx ->
      ctx = %{
        worktree: cfg.worktree,
        actor: cfg.owner,
        task_id: cfg.task_id,
        event_log: event_log,
        traceparent: attempt_ctx.traceparent
      }

      tools = Keyword.get(opts, :tools, Grio.Agent.Tools.list(ctx))
      tool_executor = Keyword.get(opts, :tool_executor, &Grio.Agent.Tools.execute/3)

      messages = [
        %{"role" => "system", "content" => system_prompt},
        %{"role" => "user", "content" => attempt_ctx.prompt}
      ]

      loop_opts =
        [
          model: cfg.model,
          traceparent: attempt_ctx.traceparent,
          max_steps: max_steps,
          tool_executor: tool_executor
        ]
        |> maybe_put(:http, Keyword.get(opts, :http))
        |> maybe_put(:observe, Keyword.get(opts, :observe))

      case Hugo.Loop.run(messages, tools, ctx, loop_opts) do
        {:ok, text, steps, tool_names, _new_messages, usage} ->
          record_usage(acc, usage, tool_names)
          {:ok, %{output: text, steps: steps, tools: tool_names, usage: usage}}

        {:error, reason} ->
          Agent.update(acc, fn st -> %{st | attempts: max(st.attempts, attempt_ctx.attempt)} end)
          {:error, %{summary: inspect_reason(reason), diagnostics: [], exit_code: 1}}
      end
    end
  end

  defp wrap_verify_fun(nil, acc) do
    fn _tier, work_result, ctx ->
      out = inspect(work_result)

      Agent.update(acc, fn st ->
        %{
          st
          | last_command: "verify:default",
            last_exit_code: 0,
            last_output: out,
            attempts: max(st.attempts, ctx.attempt)
        }
      end)

      {:ok, %{verdict: "PASS", command: "verify:default", exit_code: 0, output: out}}
    end
  end

  defp wrap_verify_fun(verify_fun, acc) when is_function(verify_fun, 3) do
    fn tier, work_result, ctx ->
      case verify_fun.(tier, work_result, ctx) do
        {:ok, receipt} when is_map(receipt) ->
          cmd = Map.get(receipt, :command) || Map.get(receipt, "command") || "verify"
          out = Map.get(receipt, :output) || Map.get(receipt, "output") || inspect(receipt)

          Agent.update(acc, fn st ->
            %{
              st
              | last_command: to_string(cmd),
                last_exit_code: 0,
                last_output: to_string(out),
                attempts: max(st.attempts, ctx.attempt)
            }
          end)

          {:ok, receipt}

        {:error, failure} = err ->
          {cmd, code, out} = extract_failure_receipt(failure)

          Agent.update(acc, fn st ->
            %{
              st
              | last_command: cmd,
                last_exit_code: code,
                last_output: out,
                attempts: max(st.attempts, ctx.attempt)
            }
          end)

          err
      end
    end
  end

  defp extract_failure_receipt(failure) when is_map(failure) do
    cmd = Map.get(failure, :command) || Map.get(failure, "command") || "verify"
    code = Map.get(failure, :exit_code) || Map.get(failure, "exit_code") || 1

    out =
      Map.get(failure, :output) || Map.get(failure, "output") ||
        Map.get(failure, :summary) || Map.get(failure, "summary") || inspect(failure)

    {to_string(cmd), if(is_integer(code), do: code, else: 1), to_string(out)}
  end

  defp extract_failure_receipt(failure), do: {"verify", 1, inspect(failure)}

  defp record_usage(acc, usage, tool_names) do
    p = Map.get(usage, :prompt_tokens, 0)
    c = Map.get(usage, :completion_tokens, 0)
    t = Map.get(usage, :total_tokens, p + c)

    Agent.update(acc, fn st ->
      %{
        st
        | tokens_in: st.tokens_in + p,
          tokens_out: st.tokens_out + c,
          total_tokens: st.total_tokens + t,
          tools: st.tools ++ tool_names,
          attempts: st.attempts + 1
      }
    end)
  end

  defp maybe_release_lease(claimed_lease, lease_opts, opts) do
    if Keyword.get(opts, :keep_lease, false) do
      claimed_lease
    else
      release_params = %{
        repo: claimed_lease["repo"],
        issue_number: claimed_lease["issue_number"],
        owner: claimed_lease["owner"],
        concurrency_token: claimed_lease["concurrency_token"]
      }

      case Lease.release(release_params, lease_opts) do
        {:ok, released} -> released
        {:error, _reason} -> claimed_lease
      end
    end
  end

  defp maybe_write_record(_record, nil), do: :ok
  defp maybe_write_record(_record, ""), do: :ok

  defp maybe_write_record(record, path) when is_binary(path) do
    case RunRecord.write_file(record, path) do
      {:ok, _path} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_pr_contract(cfg, retry_res, run_record, trace_id, acc_cmd, acc_out) do
    params = %{
      task_id: cfg.task_id,
      intent_id: cfg.intent_id,
      spec_id: cfg.spec_id,
      acs: [
        %{
          ac_id: "AC-1",
          recipe: acc_cmd,
          evidence_hash: RunRecord.sha256_hex(acc_out)
        }
      ],
      risk_class: cfg.risk_class,
      what: "Autonomous cycle completed #{cfg.task_id} on branch #{cfg.branch}.",
      why: "Satisfy Plane 2 issue ##{cfg.issue_number} with verified run_record/1 cost trail.",
      risk: "Scoped to task worktree; Judge stays advisory and human review is required.",
      rollback: "Close or revert the pull request before or after merge.",
      question: "Approve merge of #{cfg.task_id} (#{run_record["record_id"]})?",
      commit_sha: cfg.sha,
      trace_id: trace_id,
      implementer: cfg.owner,
      reviewer: cfg.reviewer
    }

    with {:ok, contract} <- PrContract.new(params) do
      _ = retry_res
      {:ok, PrContract.body(contract)}
    end
  end

  defp normalize_params(params, opts) do
    repo = fetch(params, :repo)
    issue_number = fetch(params, :issue_number)
    owner = fetch(params, :owner)
    branch = fetch(params, :branch)
    prompt = fetch(params, :prompt)
    worktree = fetch(params, :worktree)
    reviewer = fetch(params, :reviewer, "owner")

    cond do
      not non_empty_str?(repo) ->
        {:error, :invalid_repo}

      not (is_integer(issue_number) and issue_number >= 1) ->
        {:error, :invalid_issue_number}

      not non_empty_str?(owner) ->
        {:error, :invalid_owner}

      not non_empty_str?(branch) ->
        {:error, :invalid_branch}

      not non_empty_str?(prompt) ->
        {:error, :invalid_prompt}

      not non_empty_str?(worktree) ->
        {:error, :invalid_worktree}

      owner == reviewer ->
        {:error, :same_actor}

      true ->
        sha =
          fetch(params, :sha) ||
            Keyword.get(opts, :sha) ||
            "0000000"

        {:ok,
         %{
           repo: repo,
           issue_number: issue_number,
           owner: owner,
           branch: branch,
           prompt: prompt,
           worktree: worktree,
           reviewer: reviewer,
           task_id: fetch(params, :task_id, "#{repo}##{issue_number}"),
           model: fetch(params, :model, @default_model),
           sha: sha,
           workflow: fetch(params, :workflow, "local"),
           risk_class: fetch(params, :risk_class, :low),
           spec_id: fetch(params, :spec_id, "ESC-S-008"),
           intent_id: fetch(params, :intent_id, "ESC-M-V0.3"),
           ttl_s: fetch(params, :ttl_s, @default_ttl_s)
         }}
    end
  end

  defp fetch(map, key, default \\ nil) do
    str_key = Atom.to_string(key)

    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      true -> default
    end
  end

  defp maybe_put(kw, _key, nil), do: kw
  defp maybe_put(kw, key, value), do: Keyword.put(kw, key, value)

  defp non_empty_str?(v), do: is_binary(v) and byte_size(String.trim(v)) > 0

  defp inspect_reason(reason) when is_binary(reason), do: String.slice(reason, 0, 500)
  defp inspect_reason(reason), do: reason |> inspect() |> String.slice(0, 500)

  defp iso(%DateTime{} = dt) do
    dt |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end
end
