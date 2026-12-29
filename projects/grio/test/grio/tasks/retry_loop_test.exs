defmodule Grio.Tasks.RetryLoopTest do
  use ExUnit.Case, async: false

  alias Grio.Escalation.Queue
  alias Grio.State.{EventLog, Redactor}
  alias Grio.Tasks.RetryLoop

  @moduletag :redact_cli
  @t0 ~U[2026-12-29 12:00:00Z]
  @tp "00-11223344556677889900aabbccddeeff-1122334455667788-01"

  setup do
    uniq = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "grio_retry_#{uniq}.db")
    log = :"retry_log_#{uniq}"
    red = :"retry_red_#{uniq}"
    {:ok, _} = Redactor.start_link(name: red)
    {:ok, _} = EventLog.start_link(db_path: db_path, name: log, redactor_name: red)

    on_exit(fn ->
      File.rm(db_path)
      File.rm(db_path <> "-wal")
      File.rm(db_path <> "-shm")
    end)

    %{log: log}
  end

  # ESC-S-007:AC-1 — 3-attempt escalating feedback, TRACEPARENT, exhaustion escalation & L4 hard-off
  test "escalates structured diagnostics across 3 tiers sharing one traceparent", %{log: log} do
    parent = self()

    worker = fn ctx ->
      send(parent, {:worker, ctx.attempt, ctx.tier, ctx.traceparent, ctx.prompt})
      {:ok, %{attempt: ctx.attempt}}
    end

    verify = fn tier, _work, _ctx ->
      case tier.attempt do
        1 ->
          {:error, %{summary: "unit failed", diagnostics: ["foo_test failed"], exit_code: 2}}

        2 ->
          {:error, %{summary: "ratchet regressed", diagnostics: ["latency +12%"], exit_code: 3}}

        3 ->
          {:ok, %{verdict: "PASS"}}
      end
    end

    assert {:ok, res} =
             RetryLoop.run("task-pass-3", log,
               risk_class: :low,
               prompt: "Implement feature X",
               traceparent: @tp,
               worker_fun: worker,
               verify_fun: verify,
               clock: fn -> @t0 end
             )

    assert res.attempts == 3
    assert res.tier == :e2e_contract
    assert res.traceparent == @tp

    assert_receive {:worker, 1, :unit_lint, @tp, "Implement feature X"}
    assert_receive {:worker, 2, :integration_ratchet, @tp, p2}
    assert p2 =~ "unit failed"
    assert p2 =~ "foo_test failed"

    assert_receive {:worker, 3, :e2e_contract, @tp, p3}
    assert p3 =~ "unit failed"
    assert p3 =~ "ratchet regressed"
    assert p3 =~ "latency +12%"
  end

  test "opens canonical needs-owner escalation after 3 exhausted attempts", %{log: log} do
    assert {:escalated, esc} =
             RetryLoop.run("task-exhaust", log,
               risk_class: :low,
               prompt: "Fix flake",
               traceparent: @tp,
               worker_fun: fn _ctx -> {:ok, :diff} end,
               verify_fun: fn tier, _w, _c -> {:error, "fail #{tier.label}"} end,
               clock: fn -> @t0 end
             )

    assert esc.reason == :attempts_exhausted
    assert esc.attempts == 3
    assert esc.packet["label"] == "needs-owner"
    assert esc.packet["block_after_days"] == 7
    assert length(esc.packet["paths_tried"]) == 3

    {:ok, all_events} = EventLog.read_all(0, log)
    assert Queue.count_open(all_events) == 1
  end

  test "unapproved high risk escalates before invoking worker and L4 is hard-off", %{log: log} do
    assert {:error, :L4_HARD_OFF} =
             RetryLoop.run("task-l4", log, autonomy: :l4, worker_fun: fn _ -> {:ok, :nope} end)

    assert {:escalated, esc} =
             RetryLoop.run("task-high", log,
               risk_class: :high,
               worker_fun: fn _ -> flunk("worker must not run without approval") end,
               clock: fn -> @t0 end
             )

    assert esc.reason == :approval_required
    assert esc.attempts == 0
    assert esc.packet["label"] == "needs-owner"
  end
end
