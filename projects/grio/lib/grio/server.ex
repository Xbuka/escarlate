defmodule Grio.Server do
  @moduledoc """
  Local Unix-domain-socket ACP server for Grio (mode `0600` in a `0700` dir).

  Default socket path reads `GRIO_SOCKET` when non-blank, otherwise
  `~/.grio/grio.sock`. OS file permissions (`0600` inside a `0700` directory)
  restrict local socket access to the owning UID; `peer_check/2` additionally
  verifies the configured UID boundary fail-closed.
  """

  use GenServer

  alias Grio.Lease
  alias Grio.State.EventLog

  @spec default_socket_path() :: String.t()
  def default_socket_path do
    case System.get_env("GRIO_SOCKET") do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: Path.expand("~/.grio/grio.sock"), else: Path.expand(trimmed)

      _ ->
        Path.expand("~/.grio/grio.sock")
    end
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @spec socket_path(GenServer.server()) :: String.t()
  def socket_path(server), do: GenServer.call(server, :socket_path)

  @doc "Sends one JSON-line request over the Unix domain socket and returns the decoded response."
  @spec request(String.t(), term(), String.t(), map(), timeout()) ::
          {:ok, map()} | {:error, term()}
  def request(socket_path, id, method, params \\ %{}, timeout \\ 5_000) do
    opts = [:binary, active: false, packet: :line]

    with {:ok, sock} <- :gen_tcp.connect({:local, socket_path}, 0, opts, timeout) do
      try do
        line = Grio.Protocol.encode_request(id, method, params) <> "\n"

        with :ok <- :gen_tcp.send(sock, line),
             {:ok, reply} <- :gen_tcp.recv(sock, 0, timeout),
             {:ok, decoded} <- JSON.decode(String.trim(reply)) do
          {:ok, decoded}
        end
      after
        :gen_tcp.close(sock)
      end
    end
  end

  @impl true
  def init(opts) do
    default = default_socket_path()

    {socket_path, explicit?} =
      case Keyword.fetch(opts, :socket_path) do
        {:ok, path} -> {path, true}
        :error -> {default, false}
      end

    peer_uid_fun = Keyword.get(opts, :peer_uid_fun, &current_uid/0)

    protected_dir? =
      Keyword.get(
        opts,
        :protected_dir,
        not explicit? or Path.dirname(socket_path) == Path.dirname(default)
      )

    ensure_socket_dir!(socket_path, protected_dir?, peer_uid_fun)
    if File.exists?(socket_path), do: File.rm(socket_path)

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :line, ifaddr: {:local, socket_path}])

    File.chmod!(socket_path, 0o600)

    state = %{
      socket_path: socket_path,
      listen: listen,
      event_log: Keyword.get(opts, :event_log, EventLog),
      lease_adapter: Keyword.get(opts, :lease_adapter),
      lease_adapter_opts: Keyword.get(opts, :lease_adapter_opts, []),
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      peer_uid_fun: peer_uid_fun
    }

    server_pid = self()
    acceptor = spawn_link(fn -> accept_loop(server_pid, listen, socket_path, peer_uid_fun) end)
    {:ok, Map.put(state, :acceptor, acceptor)}
  end

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen)
    if File.exists?(state.socket_path), do: File.rm(state.socket_path)
    :ok
  end

  @impl true
  def handle_call(:socket_path, _from, state), do: {:reply, state.socket_path, state}

  def handle_call(:config, _from, state) do
    {:reply,
     Map.take(state, [:socket_path, :event_log, :lease_adapter, :lease_adapter_opts, :clock]),
     state}
  end

  defp accept_loop(server, listen, socket_path, peer_uid_fun) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        spawn(fn -> handle_connection(server, socket, socket_path, peer_uid_fun) end)
        accept_loop(server, listen, socket_path, peer_uid_fun)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        accept_loop(server, listen, socket_path, peer_uid_fun)
    end
  end

  defp handle_connection(server, socket, socket_path, peer_uid_fun) do
    with :ok <- peer_check(socket_path, peer_uid_fun),
         {:ok, line} <- :gen_tcp.recv(socket, 0, 5_000) do
      case Grio.Protocol.decode_request(line) do
        {:ok, %{"id" => id, "method" => method, "params" => params}} ->
          cfg = GenServer.call(server, :config)
          result = dispatch(cfg, method, params)
          send_response(socket, id, result)

        {:error, reason} ->
          send_response(socket, nil, {:error, "bad_request", format_error(reason)})
      end
    end

    :gen_tcp.close(socket)
  end

  defp dispatch(_cfg, "ping", _params) do
    {:ok, %{"pong" => true, "socket_mode" => "0600"}}
  end

  defp dispatch(cfg, "health", _params) do
    {:ok,
     %{
       "ok" => true,
       "socket_path" => cfg.socket_path,
       "event_log_alive" => alive?(cfg.event_log),
       "sandbox_os" => Atom.to_string(Grio.Sandbox.OsProfile.os())
     }}
  end

  defp dispatch(cfg, "lease.claim", params) do
    case Lease.claim(params, lease_opts(cfg)) do
      {:ok, lease} -> {:ok, lease}
      {:error, reason} -> {:error, format_error(reason), format_error(reason)}
    end
  end

  defp dispatch(cfg, "lease.renew", params) do
    case Lease.renew(params, lease_opts(cfg)) do
      {:ok, lease} -> {:ok, lease}
      {:error, reason} -> {:error, format_error(reason), format_error(reason)}
    end
  end

  defp dispatch(cfg, "lease.release", params) do
    case Lease.release(params, lease_opts(cfg)) do
      {:ok, lease} -> {:ok, lease}
      {:error, reason} -> {:error, format_error(reason), format_error(reason)}
    end
  end

  defp dispatch(cfg, "lease.expire", params) do
    case Lease.expire(params, lease_opts(cfg)) do
      {:ok, lease} -> {:ok, lease}
      {:error, reason} -> {:error, format_error(reason), format_error(reason)}
    end
  end

  defp dispatch(cfg, "lease.status", params) do
    repo = Map.get(params, "repo")
    issue_number = Map.get(params, "issue_number")

    case Lease.status(repo, issue_number, event_log: cfg.event_log) do
      {:ok, lease} -> {:ok, lease}
      {:error, reason} -> {:error, format_error(reason), format_error(reason)}
    end
  end

  defp dispatch(cfg, "escalation.check_block", params) do
    esc_id = Map.get(params, "escalation_id")

    case Grio.Escalation.Queue.enforce_block_rule(cfg.event_log, esc_id, %{actor: "grio"},
           clock: cfg.clock
         ) do
      {:ok, :open} -> {:ok, %{"status" => "open"}}
      {:ok, :blocked, packet} -> {:ok, %{"status" => "blocked", "packet" => packet}}
      {:error, reason} -> {:error, format_error(reason), format_error(reason)}
    end
  end

  defp dispatch(_cfg, "judge.calibration_mode", params) do
    case Grio.Pipeline.Judge.calibration_mode(Map.get(params, "calibration")) do
      {:gating, _cal} -> {:ok, %{"mode" => "gating"}}
      {:advisory, reason} -> {:ok, %{"mode" => "advisory", "reason" => reason}}
    end
  end

  defp dispatch(_cfg, "intake.normalize", params) do
    source = Map.get(params, "source")
    p = Map.get(params, "params", %{})

    case Grio.Intake.Trigger.normalize(source, p) do
      {:ok, intent} -> {:ok, intent}
      {:error, reason} -> {:error, "intake_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "intake.approve", params) do
    draft = Map.get(params, "draft", %{})
    owner = Map.get(params, "owner")
    owners = Map.get(params, "owners", [])

    case Grio.Intake.Align.approve(draft, owner, owners) do
      {:ok, approved} -> {:ok, approved}
      {:error, reason} -> {:error, "intake_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "intake.enqueue", params) do
    path = Map.get(params, "path")
    intent = Map.get(params, "intent", %{})

    case Grio.Intake.Queue.enqueue(path, intent) do
      :ok -> {:ok, %{"enqueued" => true}}
      {:error, reason} -> {:error, "intake_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "intake.next_approved", params) do
    path = Map.get(params, "path")

    case Grio.Intake.Queue.next_approved(path) do
      {:ok, intent} -> {:ok, intent}
      {:error, reason} -> {:error, "intake_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "inbox.open", params), do: {:ok, Grio.Inbox.open(params)}

  defp dispatch(_cfg, "inbox.list", params) do
    path = Map.get(params, "path")
    cursor = Map.get(params, "cursor")

    case Grio.Inbox.Store.list(path, cursor) do
      {:ok, items, next} -> {:ok, %{"items" => items, "cursor" => next}}
      {:error, reason} -> {:error, "inbox_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "inbox.cancel", params) do
    path = Map.get(params, "path")
    id = Map.get(params, "id")

    with {:ok, req} <- Grio.Inbox.Store.find(path, id),
         {:ok, cancelled} <- Grio.Inbox.cancel(req, Map.get(params, "actor")) do
      :ok = Grio.Inbox.Store.update(path, id, %{"status" => "cancelled"})
      {:ok, cancelled}
    else
      {:error, reason} -> {:error, "inbox_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "inbox.expire", params) do
    path = Map.get(params, "path")
    id = Map.get(params, "id")

    with {:ok, req} <- Grio.Inbox.Store.find(path, id),
         {:ok, expired} <- Grio.Inbox.expire(req, Map.get(params, "actor")) do
      :ok = Grio.Inbox.Store.update(path, id, %{"status" => "expired"})
      {:ok, expired}
    else
      {:error, reason} -> {:error, "inbox_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "intake.mark_picked", params) do
    path = Map.get(params, "path")
    id = Map.get(params, "id")

    case Grio.Intake.Queue.mark_picked(path, id) do
      :ok -> {:ok, %{"picked" => true}}
      {:error, reason} -> {:error, "intake_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "inbox.answer", params) do
    path = Map.get(params, "path")
    id = Map.get(params, "id")
    choice = Map.get(params, "choice")
    owner = Map.get(params, "owner")

    with {:ok, req} <- Grio.Inbox.Store.find(path, id),
         {:ok, answered} <- Grio.Inbox.answer(req, choice, owner) do
      :ok =
        Grio.Inbox.Store.update(path, id, %{
          "status" => "answered",
          "answer" => answered.answer
        })

      {:ok, answered}
    else
      {:error, reason} -> {:error, "inbox_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "plan.review.decide", params) do
    review = Map.get(params, "review", %{})
    decision = params |> Map.get("decision", "approve") |> to_string() |> String.to_atom()
    feedback = Map.get(params, "feedback", "")

    case Grio.Plan.Review.decide(review, decision, feedback) do
      {:ok, r} -> {:ok, r}
      {:error, reason} -> {:error, "plan_error", format_error(reason)}
    end
  end

  defp dispatch(_cfg, "plan.review.diff", params) do
    a = Map.get(params, "a", %{})
    b = Map.get(params, "b", %{})
    {:ok, Grio.Plan.Review.diff(a, b)}
  end

  defp dispatch(_cfg, "autonomy.run", params) do
    queue = Map.get(params, "queue", [])
    ctx = Map.get(params, "ctx", %{})
    {:ok, Grio.Autonomy.Runner.run(queue, ctx, [])}
  end

  defp dispatch(cfg, "inbox.wait_free", params), do: dispatch(cfg, "inbox.list", params)

  defp dispatch(_cfg, method, _params) do
    {:error, "unknown_method", "unknown method: #{inspect(method)}"}
  end

  defp lease_opts(cfg) do
    [
      event_log: cfg.event_log,
      adapter: cfg.lease_adapter,
      adapter_opts: cfg.lease_adapter_opts,
      clock: cfg.clock
    ]
  end

  defp alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp alive?(name) when is_atom(name), do: Process.whereis(name) != nil
  defp alive?(_), do: false

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(reason), do: inspect(reason)

  defp send_response(socket, id, {:ok, result}) do
    :gen_tcp.send(socket, Grio.Protocol.encode_response(id, true, result) <> "\n")
  end

  defp send_response(socket, id, {:error, code, _message}) do
    :gen_tcp.send(socket, Grio.Protocol.encode_response(id, false, code) <> "\n")
  end

  defp ensure_socket_dir!(socket_path, protected_dir?, peer_uid_fun) do
    dir = Path.dirname(socket_path)
    created? = not File.dir?(dir)
    if created?, do: File.mkdir_p!(dir)

    if protected_dir? do
      stat = File.stat!(dir)
      uid = peer_uid_fun.()

      if is_nil(uid) or stat.uid != uid do
        raise "refusing to start grio server: socket dir #{dir} is owned by uid #{stat.uid}, expected uid #{inspect(uid)}"
      end

      File.chmod!(dir, 0o700)
    else
      if created?, do: File.chmod!(dir, 0o700)
    end

    :ok
  end

  defp peer_check(socket_path, peer_uid_fun) do
    case File.stat(socket_path) do
      {:ok, stat} ->
        uid = peer_uid_fun.()
        if is_integer(uid) and stat.uid == uid, do: :ok, else: {:error, :peer_denied}

      {:error, _} ->
        {:error, :peer_denied}
    end
  end

  defp current_uid do
    case System.cmd("id", ["-u"], stderr_to_stdout: true) do
      {out, 0} ->
        case Integer.parse(String.trim(out)) do
          {n, ""} -> n
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end
end
