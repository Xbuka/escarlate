defmodule Grio.Cycle.RunnerTest do
  use ExUnit.Case, async: true

  alias Grio.Cycle.Runner
  alias Grio.Escalation.Queue
  alias Grio.Lease
  alias Grio.Lease.Adapters.MemoryAdapter
  alias Grio.State.{EventLog, Redactor}

  @moduletag :redact_cli
  @t0 ~U[2026-12-29 14:00:00Z]
  @tp "00-abcdef0123456789abcdef0123456789-0123456789abcdef-01"

  setup do
    uniq = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "grio_cycle_test_#{uniq}.db")
    worktree = Path.join(System.tmp_dir!(), "grio_cycle_wt_#{uniq}")
    record_path = Path.join(System.tmp_dir!(), "grio_cycle_rec_#{uniq}.json")
    log = :"cycle_log_#{uniq}"
    red = :"cycle_red_#{uniq}"

    File.mkdir_p!(worktree)
    File.write!(Path.join(worktree, "note.txt"), "legacy workshop.gate\n")

    {:ok, _} = Redactor.start_link(name: red)
    {:ok, _} = EventLog.start_link(db_path: db_path, name: log, redactor_name: red)
    {:ok, mem} = MemoryAdapter.start_link()

    on_exit(fn ->
      File.rm_rf(worktree)
      File.rm(record_path)
      File.rm(db_path)
      File.rm(db_path <> "-wal")
      File.rm(db_path <> "-shm")
    end)

    %{log: log, mem: mem, worktree: worktree, record_path: record_path}
  end

  # ESC-S-008:AC-1 — full cycle with tool call, diagnostic retry, traceparent, run_record/1 & lease release
  test "completes end-to-end cycle with retry feedback, run_record/1, advisory judge, and lease release",
       %{log: log, mem: mem, worktree: worktree, record_path: record_path} do
    parent = self()
    {:ok, step_agent} = Agent.start_link(fn -> 0 end)
    {:ok, verify_agent} = Agent.start_link(fn -> 0 end)

    http = fn body, meta ->
      send(parent, {:http, meta.traceparent, meta.provider, body["messages"]})
      call_idx = Agent.get_and_update(step_agent, fn n -> {n + 1, n + 1} end)

      case call_idx do
        1 ->
          {:ok,
           %{
             "choices" => [
               %{
                 "message" => %{
                   "role" => "assistant",
                   "content" => nil,
                   "tool_calls" => [
                     %{
                       "id" => "tc-1",
                       "type" => "function",
                       "function" => %{
                         "name" => "edit_file",
                         "arguments" =>
                           JSON.encode!(%{
                             "path" => "note.txt",
                             "old" => "workshop.gate",
                             "new" => "grio.gate"
                           })
                       }
                     }
                   ]
                 }
               }
             ]
           }, %{prompt_tokens: 40, completion_tokens: 20, total_tokens: 60}}

        2 ->
          {:ok,
           %{
             "choices" => [
               %{
                 "message" => %{
                   "role" => "assistant",
                   "content" => "Renamed workshop.gate to grio.gate in note.txt."
                 }
               }
             ]
           }, %{prompt_tokens: 50, completion_tokens: 10, total_tokens: 60}}

        3 ->
          {:ok,
           %{
             "choices" => [
               %{
                 "message" => %{
                   "role" => "assistant",
                   "content" => "Verified note.txt after diagnostic feedback."
                 }
               }
             ]
           }, %{prompt_tokens: 60, completion_tokens: 15, total_tokens: 75}}
      end
    end

    verify_fun = fn tier, _work, _ctx ->
      v_idx = Agent.get_and_update(verify_agent, fn n -> {n + 1, n + 1} end)

      if v_idx == 1 do
        {:error,
         %{
           summary: "first check failed",
           diagnostics: ["expected second confirmation"],
           exit_code: 2,
           command: "mix check.tier1",
           output: "check failed"
         }}
      else
        {:ok,
         %{
           verdict: "PASS",
           command: "mix check.#{tier.label}",
           exit_code: 0,
           output: "ok"
         }}
      end
    end

    assert {:ok, res} =
             Runner.run(
               %{
                 repo: "Xbuka/escarlate",
                 issue_number: 99,
                 owner: "grio-test",
                 branch: "feat/cycle-test",
                 model: "capoeira/qwen4-mtplx",
                 prompt: "Rename workshop.gate to grio.gate in note.txt",
                 worktree: worktree,
                 sha: "abcdef1234567"
               },
               event_log: log,
               adapter: MemoryAdapter,
               adapter_opts: [agent: mem],
               http: http,
               verify_fun: verify_fun,
               traceparent: @tp,
               record_out: record_path,
               clock: fn -> @t0 end
             )

    assert res.status == :ready_for_review
    assert res.traceparent == @tp
    assert res.retry.attempts == 2
    assert res.lease["state"] == "released"
    assert res.judge.mode == :advisory
    assert res.judge.gating_allowed == false
    assert res.pr_contract =~ "Auto-merge: disabled"
    assert res.pr_contract =~ "Xbuka/escarlate#99"
    assert File.read!(Path.join(worktree, "note.txt")) == "legacy grio.gate\n"

    assert res.run_record["schema_version"] == "run_record/1"
    assert res.run_record["provider"] == "capoeira"
    assert res.run_record["verdict"] == "pass"
    assert res.run_record["attempt"] == 2
    assert res.run_record["parent_record_id"] == "run-abcdef123456-1"
    assert res.run_record["cost"]["tokens_in"] == 150
    assert res.run_record["cost"]["tokens_out"] == 45
    assert res.run_record["cost"]["usd"] == 0.0
    assert File.exists?(record_path)

    decoded = record_path |> File.read!() |> JSON.decode!()
    assert decoded["record_id"] == res.run_record["record_id"]

    assert_receive {:http, @tp, "capoeira", _msgs1}
    assert_receive {:http, @tp, "capoeira", _msgs2}
    assert_receive {:http, @tp, "capoeira", retry_msgs}

    assert Enum.any?(
             retry_msgs,
             &String.contains?(to_string(&1["content"]), "first check failed")
           )

    {:ok, stored_lease} = Lease.status("Xbuka/escarlate", 99, event_log: log)
    assert stored_lease["state"] == "released"
  end

  # ESC-S-008:AC-2 — exhaustion opens needs-owner escalation, emits fail run_record/1 & releases lease
  test "escalates to needs-owner and writes fail run_record/1 after exhausting attempts",
       %{log: log, mem: mem, worktree: worktree, record_path: record_path} do
    assert {:escalated, esc} =
             Runner.run(
               %{
                 repo: "Xbuka/escarlate",
                 issue_number: 100,
                 owner: "grio-test",
                 branch: "feat/cycle-fail",
                 model: "capoeira/qwen4-mtplx",
                 prompt: "Impossible change",
                 worktree: worktree,
                 sha: "1234567abcdef"
               },
               event_log: log,
               adapter: MemoryAdapter,
               adapter_opts: [agent: mem],
               worker_fun: fn _ctx ->
                 {:ok, %{output: "tried", steps: 1, tools: [], usage: %{}}}
               end,
               verify_fun: fn tier, _w, _c ->
                 {:error,
                  %{
                    summary: "failed #{tier.label}",
                    diagnostics: ["boom"],
                    exit_code: 3,
                    command: "mix test",
                    output: "boom"
                  }}
               end,
               max_attempts: 2,
               traceparent: @tp,
               record_out: record_path,
               clock: fn -> @t0 end
             )

    assert esc.escalation.reason == :attempts_exhausted
    assert esc.escalation.packet["label"] == "needs-owner"
    assert esc.escalation.packet["block_after_days"] == 7
    assert esc.lease["state"] == "released"
    assert esc.run_record["verdict"] == "fail"
    assert esc.run_record["acceptance"]["exit_code"] == 3
    assert File.exists?(record_path)

    {:ok, all_events} = EventLog.read_all(0, log)
    assert Queue.count_open(all_events) == 1
  end

  # ESC-S-008:AC-3 — L4 hard-off and double-claim refusal before calling the model
  test "refuses L4 before claiming lease and refuses double-claimed issue without invoking worker",
       %{log: log, mem: mem, worktree: worktree} do
    assert {:error, :L4_HARD_OFF} =
             Runner.run(
               %{
                 repo: "Xbuka/escarlate",
                 issue_number: 101,
                 owner: "grio-test",
                 branch: "feat/l4",
                 prompt: "Nope",
                 worktree: worktree
               },
               event_log: log,
               adapter: MemoryAdapter,
               adapter_opts: [agent: mem],
               autonomy: :l4,
               clock: fn -> @t0 end
             )

    assert {:error, :not_found} = Lease.status("Xbuka/escarlate", 101, event_log: log)

    assert {:ok, _} =
             Lease.claim(
               %{
                 repo: "Xbuka/escarlate",
                 issue_number: 102,
                 owner: "other-agent",
                 branch: "feat/other"
               },
               event_log: log,
               adapter: MemoryAdapter,
               adapter_opts: [agent: mem],
               clock: fn -> @t0 end
             )

    assert {:error, :already_claimed} =
             Runner.run(
               %{
                 repo: "Xbuka/escarlate",
                 issue_number: 102,
                 owner: "grio-test",
                 branch: "feat/second",
                 prompt: "Should not run",
                 worktree: worktree
               },
               event_log: log,
               adapter: MemoryAdapter,
               adapter_opts: [agent: mem],
               worker_fun: fn _ -> flunk("worker must not run on already_claimed issue") end,
               clock: fn -> @t0 end
             )
  end
end
