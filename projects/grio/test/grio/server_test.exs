defmodule Grio.ServerTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias Grio.Lease.Adapters.MemoryAdapter
  alias Grio.Server
  alias Grio.State.{EventLog, Redactor}

  @moduletag :redact_cli

  setup do
    uniq = System.unique_integer([:positive])
    # Keep Unix domain socket path short (macOS sun_path limit is 104 bytes).
    sock_dir = "/tmp/grio_srv_#{uniq}"
    sock_path = Path.join(sock_dir, "g.sock")
    db_path = Path.join(sock_dir, "state.db")
    log_name = :"grio_srv_log_#{uniq}"
    red_name = :"grio_srv_red_#{uniq}"

    {:ok, _} = Redactor.start_link(name: red_name)
    {:ok, _} = EventLog.start_link(db_path: db_path, name: log_name, redactor_name: red_name)
    {:ok, agent} = MemoryAdapter.start_link()

    clock_agent = start_supervised!({Agent, fn -> ~U[2026-12-29 12:00:00Z] end})
    clock = fn -> Agent.get(clock_agent, & &1) end

    {:ok, server} =
      Server.start_link(
        socket_path: sock_path,
        protected_dir: true,
        event_log: log_name,
        lease_adapter: MemoryAdapter,
        lease_adapter_opts: [agent: agent],
        clock: clock
      )

    on_exit(fn ->
      if Process.alive?(server), do: GenServer.stop(server)
      File.rm_rf!(sock_dir)
    end)

    %{
      sock_dir: sock_dir,
      sock_path: sock_path,
      db_path: db_path,
      log: log_name,
      red: red_name,
      clock_agent: clock_agent
    }
  end

  # ESC-S-006:AC-4 — socket mode 0600 inside 0700 dir, default GRIO_SOCKET, RPC & WAL recovery
  test "enforces 0700 dir / 0600 socket permissions and GRIO_SOCKET default" do
    saved = System.get_env("GRIO_SOCKET")

    try do
      System.put_env("GRIO_SOCKET", "/tmp/custom_grio.sock")
      assert Server.default_socket_path() == "/tmp/custom_grio.sock"
      System.delete_env("GRIO_SOCKET")
      assert Server.default_socket_path() == Path.expand("~/.grio/grio.sock")
    after
      if saved, do: System.put_env("GRIO_SOCKET", saved), else: System.delete_env("GRIO_SOCKET")
    end
  end

  test "serves ping, health, lease lifecycle RPCs and recovers after EventLog kill", ctx do
    assert (File.stat!(ctx.sock_dir).mode &&& 0o777) == 0o700
    assert (File.stat!(ctx.sock_path).mode &&& 0o777) == 0o600

    assert {:ok, %{"ok" => true, "result" => %{"pong" => true, "socket_mode" => "0600"}}} =
             Server.request(ctx.sock_path, 1, "ping")

    assert {:ok, %{"ok" => true, "result" => %{"ok" => true, "event_log_alive" => true}}} =
             Server.request(ctx.sock_path, 2, "health")

    claim_params = %{
      "repo" => "Xbuka/escarlate",
      "issue_number" => 11,
      "owner" => "grio-1",
      "branch" => "feat/11"
    }

    assert {:ok, %{"ok" => true, "result" => claimed}} =
             Server.request(ctx.sock_path, 3, "lease.claim", claim_params)

    token = claimed["concurrency_token"]
    assert claimed["state"] == "claimed"

    assert {:ok, %{"ok" => false, "error" => "already_claimed"}} =
             Server.request(
               ctx.sock_path,
               4,
               "lease.claim",
               Map.put(claim_params, "owner", "grio-2")
             )

    assert {:ok, %{"ok" => true, "result" => renewed}} =
             Server.request(ctx.sock_path, 5, "lease.renew", %{
               "repo" => "Xbuka/escarlate",
               "issue_number" => 11,
               "owner" => "grio-1",
               "concurrency_token" => token
             })

    assert renewed["heartbeat_at"] == "2026-12-29T12:00:00Z"

    # Restart EventLog behind the running server (lost_ack_events == 0).
    pid = Process.whereis(ctx.log)
    ref = Process.monitor(pid)
    Process.unlink(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    {:ok, _} = EventLog.start_link(db_path: ctx.db_path, name: ctx.log, redactor_name: ctx.red)

    assert {:ok, %{"ok" => true, "result" => ^renewed}} =
             Server.request(ctx.sock_path, 6, "lease.status", %{
               "repo" => "Xbuka/escarlate",
               "issue_number" => 11
             })

    # Advance past expiry and reclaim cleanly via lease.expire -> lease.claim.
    Agent.update(ctx.clock_agent, fn _ -> ~U[2026-12-29 12:31:00Z] end)

    assert {:ok, %{"ok" => true, "result" => %{"state" => "expired"}}} =
             Server.request(ctx.sock_path, 7, "lease.expire", %{
               "repo" => "Xbuka/escarlate",
               "issue_number" => 11
             })

    assert {:ok, %{"ok" => true, "result" => reclaimed}} =
             Server.request(
               ctx.sock_path,
               8,
               "lease.claim",
               Map.put(claim_params, "owner", "grio-2")
             )

    assert reclaimed["attempt"] == 2

    assert {:ok, %{"ok" => true, "result" => %{"state" => "released"}}} =
             Server.request(ctx.sock_path, 9, "lease.release", %{
               "repo" => "Xbuka/escarlate",
               "issue_number" => 11,
               "owner" => "grio-2",
               "concurrency_token" => reclaimed["concurrency_token"]
             })
  end

  test "rejects mismatched or nil peer UID fail-closed" do
    uniq = System.unique_integer([:positive])
    dir = "/tmp/grio_deny_#{uniq}"
    sock = Path.join(dir, "g.sock")

    {:ok, srv} =
      Server.start_link(
        socket_path: sock,
        protected_dir: false,
        peer_uid_fun: fn -> -1 end
      )

    on_exit(fn ->
      if Process.alive?(srv), do: GenServer.stop(srv)
      File.rm_rf!(dir)
    end)

    assert {:error, reason} = Server.request(sock, 1, "ping")
    assert reason in [:closed, :econnreset, :epipe]
  end
end
