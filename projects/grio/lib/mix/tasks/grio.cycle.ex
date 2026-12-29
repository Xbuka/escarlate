defmodule Mix.Tasks.Grio.Cycle do
  @moduledoc """
  Runs one end-to-end autonomous ADLC cycle via `Grio.Cycle.Runner`.

      mix grio.cycle --repo Xbuka/escarlate --issue 18 --owner grio-v03 \\
        --branch feat/ec1 --model capoeira/qwen4-mtplx \\
        --prompt "Update legacy mix command strings" --worktree /path/to/worktree \\
        --verify-cmd "mix test" --record-out /path/to/run_record.json \\
        [--adapter gh|memory|none] [--db /tmp/grio-cycle.db]
  """

  use Mix.Task
  @requirements ["app.start"]
  @shortdoc "Execute one autonomous ADLC cycle (lease + retry + hugo + judge + run_record/1)"

  alias Grio.Cycle.Runner
  alias Grio.Lease.Adapters.{GhAdapter, MemoryAdapter}
  alias Grio.State.{EventLog, Redactor}

  @switches [
    repo: :string,
    issue: :integer,
    owner: :string,
    branch: :string,
    model: :string,
    prompt: :string,
    worktree: :string,
    verify_cmd: :string,
    record_out: :string,
    db: :string,
    adapter: :string,
    sha: :string,
    max_steps: :integer,
    max_attempts: :integer,
    risk_class: :string,
    spec_id: :string,
    usd: :float,
    keep_lease: :boolean
  ]

  @risk_classes %{
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "critical" => :critical
  }

  @impl Mix.Task
  def run(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      IO.puts(:stderr, "Invalid options: #{inspect(invalid)}")
      System.halt(1)
    end

    worktree = Keyword.get(opts, :worktree) || File.cwd!()
    sha = Keyword.get(opts, :sha) || resolve_git_sha(worktree)
    risk_class = Map.get(@risk_classes, Keyword.get(opts, :risk_class, "low"), :low)

    uniq = System.unique_integer([:positive])
    db_path = Keyword.get(opts, :db) || Path.join(System.tmp_dir!(), "grio_cycle_#{uniq}.db")

    {:ok, _red_pid} = ensure_redactor()
    {:ok, log_pid} = EventLog.start_link(db_path: db_path, name: nil, redactor_name: Redactor)

    {adapter, adapter_opts} = resolve_adapter(Keyword.get(opts, :adapter, "gh"))

    params = %{
      repo: Keyword.get(opts, :repo),
      issue_number: Keyword.get(opts, :issue),
      owner: Keyword.get(opts, :owner, "grio-v03"),
      branch: Keyword.get(opts, :branch),
      model: Keyword.get(opts, :model, "capoeira/qwen4-mtplx"),
      prompt: Keyword.get(opts, :prompt),
      worktree: worktree,
      sha: sha,
      risk_class: risk_class,
      spec_id: Keyword.get(opts, :spec_id, "ESC-S-008")
    }

    verify_fun = build_verify_fun(Keyword.get(opts, :verify_cmd), worktree)

    runner_opts =
      [
        event_log: log_pid,
        max_steps: Keyword.get(opts, :max_steps, 12),
        max_attempts: Keyword.get(opts, :max_attempts, 3),
        record_out: Keyword.get(opts, :record_out),
        usd: Keyword.get(opts, :usd, 0.0),
        keep_lease: Keyword.get(opts, :keep_lease, false)
      ]
      |> maybe_put(:adapter, adapter)
      |> maybe_put(:adapter_opts, adapter_opts)
      |> maybe_put(:verify_fun, verify_fun)

    result =
      try do
        Runner.run(params, runner_opts)
      after
        if Process.alive?(log_pid), do: GenServer.stop(log_pid)
      end

    case result do
      {:ok, res} ->
        IO.puts(
          JSON.encode!(%{
            status: "ok",
            record_id: res.run_record["record_id"],
            verdict: res.run_record["verdict"],
            provider: res.run_record["provider"],
            model: res.run_record["model"],
            cost: res.run_record["cost"],
            traceparent: res.traceparent,
            trace_id: res.trace_id,
            lease_state: res.lease["state"],
            judge_mode: to_string(res.judge.mode),
            judge_verdict: to_string(res.judge.verdict),
            attempts: res.retry.attempts,
            tools: res.retry.work[:tools] || []
          })
        )

      {:escalated, esc} ->
        IO.puts(
          JSON.encode!(%{
            status: "escalated",
            reason: to_string(esc.escalation.reason),
            escalation_id: esc.escalation.escalation_id,
            record_id: esc.run_record["record_id"],
            verdict: esc.run_record["verdict"],
            cost: esc.run_record["cost"],
            traceparent: esc.traceparent,
            lease_state: esc.lease["state"]
          })
        )

        System.halt(2)

      {:error, reason} ->
        IO.puts(JSON.encode!(%{status: "error", reason: inspect(reason)}))
        System.halt(1)
    end
  end

  defp ensure_redactor do
    case Process.whereis(Redactor) do
      nil -> Redactor.start_link(name: Redactor)
      pid -> {:ok, pid}
    end
  end

  defp resolve_adapter("gh"), do: {GhAdapter, []}

  defp resolve_adapter("memory") do
    {:ok, agent} = MemoryAdapter.start_link()
    {MemoryAdapter, [agent: agent]}
  end

  defp resolve_adapter("none"), do: {nil, nil}

  defp resolve_adapter(other) do
    Mix.raise("Unsupported --adapter #{inspect(other)}; expected gh, memory, or none")
  end

  defp build_verify_fun(nil, _worktree), do: nil
  defp build_verify_fun("", _worktree), do: nil

  defp build_verify_fun(cmd, worktree) when is_binary(cmd) do
    fn _tier, _work, _ctx ->
      case System.cmd("sh", ["-c", cmd], cd: worktree, stderr_to_stdout: true) do
        {out, 0} ->
          {:ok, %{verdict: "PASS", command: cmd, exit_code: 0, output: out}}

        {out, code} ->
          diags =
            out
            |> String.split("\n", trim: true)
            |> Enum.take(-20)

          {:error,
           %{
             summary: "verify exited #{code}",
             diagnostics: diags,
             exit_code: code,
             command: cmd,
             output: out
           }}
      end
    end
  end

  defp resolve_git_sha(worktree) do
    case System.cmd("git", ["-C", worktree, "rev-parse", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} ->
        trimmed = String.trim(sha)
        if Regex.match?(~r/\A[0-9a-f]{7,40}\z/, trimmed), do: trimmed, else: "0000000"

      _ ->
        "0000000"
    end
  end

  defp maybe_put(kw, _key, nil), do: kw
  defp maybe_put(kw, key, value), do: Keyword.put(kw, key, value)
end
