defmodule Grio.Escalation.NeedsOwnerTest do
  use ExUnit.Case, async: false

  alias Grio.Escalation.{NeedsOwner, Queue}
  alias Grio.State.{EventLog, Projection, Redactor}

  @moduletag :redact_cli
  @t0 ~U[2026-12-29 12:00:00Z]
  @t_6d23h ~U[2027-01-05 11:00:00Z]
  @t_7d ~U[2027-01-05 12:00:00Z]
  @tp "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01"

  setup do
    uniq = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "grio_needs_owner_#{uniq}.db")
    log = :"needs_owner_log_#{uniq}"
    red = :"needs_owner_red_#{uniq}"
    {:ok, _} = Redactor.start_link(name: red)
    {:ok, _} = EventLog.start_link(db_path: db_path, name: log, redactor_name: red)

    on_exit(fn ->
      File.rm(db_path)
      File.rm(db_path <> "-wal")
      File.rm(db_path <> "-shm")
    end)

    %{log: log}
  end

  defp base_params do
    %{
      question: "Resume or close after 3 retries?",
      options: ["resume", "close"],
      recommendation: "close",
      summary: "Exhausted retry loop on contract check.",
      spec_links: [["ESC-S-007", "AC-2"]],
      task_links: ["ESC-T-007-01"],
      evidence_hashes: ["trace:abc"],
      diff_refs: [],
      paths_tried: [
        "attempt 1 unit/lint",
        "attempt 2 integration/ratchet",
        "attempt 3 e2e/contract"
      ],
      risk: :medium,
      rollback: "No changes merged.",
      traceparent: @tp
    }
  end

  # ESC-S-007:AC-2 — needs-owner label, 7-day unanswered block rule, schema invariants
  test "enforces 7-day unanswered block rule and updates Queue and Projection", %{log: log} do
    assert {:ok, esc_id, packet} =
             Queue.open_needs_owner(log, "task-7d", base_params(), %{actor: "grio"},
               clock: fn -> @t0 end
             )

    assert packet["schema_version"] == "escalation_packet/1"
    assert packet["label"] == "needs-owner"
    assert packet["block_after_days"] == 7
    assert packet["status"] == "open"

    assert {:ok, :open} =
             Queue.enforce_block_rule(log, esc_id, %{actor: "grio"}, clock: fn -> @t_6d23h end)

    assert {:ok, :blocked, blocked} =
             Queue.enforce_block_rule(log, esc_id, %{actor: "grio"}, clock: fn -> @t_7d end)

    assert blocked["status"] == "blocked"
    assert blocked["blocked_at"] == "2027-01-05T12:00:00Z"

    {:ok, all_events} = EventLog.read_all(0, log)
    assert Queue.count_open(all_events) == 0
    assert {:ok, :blocked} = Queue.get_escalation_state(esc_id, all_events)

    {:ok, task_events} = EventLog.read_stream("task:task-7d", log)
    assert Projection.rebuild(task_events).state == "blocked"

    assert {:error, :not_open} =
             Queue.enforce_block_rule(log, esc_id, %{actor: "grio"}, clock: fn -> @t_7d end)
  end

  test "NeedsOwner validates fail-closed conditionals" do
    {:ok, open} =
      NeedsOwner.new(Map.merge(base_params(), %{escalation_id: "esc_1", task_id: "t1"}), @t0)

    assert {:error, :invalid_label} = NeedsOwner.validate(Map.put(open, "label", "other"))

    assert {:error, :invalid_block_days} =
             NeedsOwner.validate(Map.put(open, "block_after_days", 3))

    assert {:error, {:unknown_keys, ["extra"]}} = NeedsOwner.validate(Map.put(open, "extra", 1))

    assert {:error, :blocked_missing_timestamp} =
             NeedsOwner.validate(Map.put(open, "status", "blocked"))

    assert {:error, :not_due} = NeedsOwner.mark_blocked(open, @t_6d23h)

    assert {:ok, answered} = NeedsOwner.mark_answered(open, "resume", "owner", @t_6d23h)
    assert answered["status"] == "answered_resume"
    assert answered["answered_by"] == "owner"
    assert answered["answered_at"] == "2027-01-05T11:00:00Z"
  end
end
