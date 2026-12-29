defmodule Grio.Lease.DurabilityTest do
  use ExUnit.Case, async: false

  alias Grio.Lease
  alias Grio.Lease.Adapters.MemoryAdapter
  alias Grio.State.{EventLog, Redactor}

  @moduletag :redact_cli
  @t0 ~U[2026-12-29 12:00:00Z]

  setup do
    uniq = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "grio_lease_dur_#{uniq}.db")
    log_name = :"lease_dur_log_#{uniq}"
    red_name = :"lease_dur_red_#{uniq}"
    {:ok, _} = Redactor.start_link(name: red_name)
    {:ok, _} = EventLog.start_link(db_path: db_path, name: log_name, redactor_name: red_name)
    {:ok, agent} = MemoryAdapter.start_link()

    on_exit(fn ->
      File.rm(db_path)
      File.rm(db_path <> "-wal")
      File.rm(db_path <> "-shm")
    end)

    %{db_path: db_path, log: log_name, red: red_name, agent: agent}
  end

  # ESC-S-006:AC-3 — single-winner concurrency and kill/restart recovery (lost_ack_events == 0)
  test "8 concurrent claims yield exactly 1 winner and survive WAL kill/restart", ctx do
    opts = [
      event_log: ctx.log,
      adapter: MemoryAdapter,
      adapter_opts: [agent: ctx.agent],
      clock: fn -> @t0 end
    ]

    results =
      1..8
      |> Task.async_stream(
        fn idx ->
          Lease.claim(
            %{
              repo: "Xbuka/escarlate",
              issue_number: 11,
              owner: "worker-#{idx}",
              branch: "feat/w#{idx}"
            },
            opts
          )
        end,
        max_concurrency: 8,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, res} -> res end)

    winners = Enum.filter(results, &match?({:ok, _}, &1))
    losers = Enum.filter(results, &match?({:error, _}, &1))

    assert length(winners) == 1
    assert length(losers) == 7
    {:ok, before_kill} = hd(winners)

    # Unlink before kill so test process survives and verify WAL recovery.
    log_pid = Process.whereis(ctx.log)
    red_pid = Process.whereis(ctx.red)
    ref = Process.monitor(log_pid)
    Process.unlink(log_pid)
    Process.exit(log_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^log_pid, _}, 1_000

    red_ref = Process.monitor(red_pid)
    Process.unlink(red_pid)
    Process.exit(red_pid, :kill)
    assert_receive {:DOWN, ^red_ref, :process, ^red_pid, _}, 1_000

    {:ok, _} = Redactor.start_link(name: ctx.red)
    {:ok, _} = EventLog.start_link(db_path: ctx.db_path, name: ctx.log, redactor_name: ctx.red)

    assert {:ok, after_restart} = Lease.status("Xbuka/escarlate", 11, event_log: ctx.log)
    assert after_restart == before_kill
  end
end
