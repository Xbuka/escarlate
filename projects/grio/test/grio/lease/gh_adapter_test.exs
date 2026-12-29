defmodule Grio.Lease.GhAdapterTest do
  use ExUnit.Case, async: true

  alias Grio.Lease.Adapters.GhAdapter
  alias Grio.Lease.Contract

  @t0 ~U[2026-12-29 12:00:00Z]
  @t_after ~U[2026-12-29 12:45:00Z]

  defp claimed_lease(owner, token, now \\ @t0, attempt \\ 0) do
    {:ok, ready} = Contract.new_ready("Xbuka/escarlate", 11)
    base = Map.put(ready, "attempt", attempt)

    {:ok, lease} =
      Contract.claim(
        base,
        %{owner: owner, branch: "feat/#{owner}", concurrency_token: token},
        now
      )

    lease
  end

  # ESC-S-006:AC-2 — offline GhAdapter contract tests via injected cmd_fun
  test "apply_claim succeeds when post-write read-back shows our token first" do
    lease = claimed_lease("grio-1", "tok-win")
    marker = GhAdapter.format_marker(lease)
    parent = self()

    cmd_fun = fn "gh", args, _opts ->
      send(parent, {:gh, args})

      case args do
        ["issue", "view", _, "-R", _, "--json", "state,labels,comments"] ->
          {JSON.encode!(%{
             "state" => "OPEN",
             "labels" => [%{"name" => "state:ready"}],
             "comments" => []
           }), 0}

        ["issue", "edit" | _] ->
          {"", 0}

        ["issue", "comment" | _] ->
          {"", 0}

        ["issue", "view", _, "-R", _, "--json", "comments"] ->
          {JSON.encode!(%{"comments" => [%{"body" => marker}]}), 0}
      end
    end

    assert {:ok, ^lease} = GhAdapter.apply_claim(lease, cmd_fun: cmd_fun, clock: fn -> @t0 end)

    assert_receive {:gh,
                    [
                      "issue",
                      "edit",
                      "11",
                      "-R",
                      "Xbuka/escarlate",
                      "--add-label",
                      "state:claimed",
                      "--remove-label",
                      "state:ready"
                    ]}

    assert_receive {:gh, ["issue", "comment", "11" | _]}
  end

  test "apply_claim returns :double_claim_lost when another active claim wins read-back" do
    loser = claimed_lease("grio-loser", "tok-loser")
    winner = claimed_lease("grio-winner", "tok-winner")

    cmd_fun = fn "gh", args, _opts ->
      case args do
        ["issue", "view", _, "-R", _, "--json", "state,labels,comments"] ->
          {JSON.encode!(%{"state" => "OPEN", "labels" => [], "comments" => []}), 0}

        ["issue", "edit" | _] ->
          {"", 0}

        ["issue", "comment" | _] ->
          {"", 0}

        ["issue", "view", _, "-R", _, "--json", "comments"] ->
          comments = [
            %{"body" => GhAdapter.format_marker(winner)},
            %{"body" => GhAdapter.format_marker(loser)}
          ]

          {JSON.encode!(%{"comments" => comments}), 0}
      end
    end

    assert {:error, :double_claim_lost} =
             GhAdapter.apply_claim(loser, cmd_fun: cmd_fun, clock: fn -> @t0 end)
  end

  test "fetch_state and apply_claim refuse closed or blocked issues and allow stale reclaim" do
    closed_cmd = fn "gh", _, _ ->
      {JSON.encode!(%{"state" => "CLOSED", "labels" => [], "comments" => []}), 0}
    end

    assert {:error, :issue_closed} =
             GhAdapter.fetch_state("Xbuka/escarlate", 11, cmd_fun: closed_cmd)

    blocked_cmd = fn "gh", _, _ ->
      {JSON.encode!(%{
         "state" => "OPEN",
         "labels" => [%{"name" => "state:blocked"}],
         "comments" => []
       }), 0}
    end

    assert {:ok, %{"state" => "blocked"}} =
             GhAdapter.fetch_state("Xbuka/escarlate", 11,
               cmd_fun: blocked_cmd,
               clock: fn -> @t0 end
             )

    stale = claimed_lease("grio-old", "tok-old", @t0)
    reclaim = claimed_lease("grio-new", "tok-new", @t_after, 1)

    stale_cmd = fn "gh", args, _ ->
      case args do
        ["issue", "view", _, "-R", _, "--json", "state,labels,comments"] ->
          {JSON.encode!(%{
             "state" => "OPEN",
             "labels" => [%{"name" => "state:claimed"}],
             "comments" => [%{"body" => GhAdapter.format_marker(stale)}]
           }), 0}

        ["issue", "edit" | _] ->
          {"", 0}

        ["issue", "comment" | _] ->
          {"", 0}

        ["issue", "view", _, "-R", _, "--json", "comments"] ->
          {JSON.encode!(%{
             "comments" => [
               %{"body" => GhAdapter.format_marker(stale)},
               %{"body" => GhAdapter.format_marker(reclaim)}
             ]
           }), 0}
      end
    end

    assert {:ok, ^reclaim} =
             GhAdapter.apply_claim(reclaim, cmd_fun: stale_cmd, clock: fn -> @t_after end)
  end

  test "apply_heartbeat, apply_release, and apply_expire succeed cleanly" do
    lease = claimed_lease("grio-1", "tok-1")

    {:ok, released} =
      Contract.release(lease, %{owner: "grio-1", concurrency_token: "tok-1"}, @t_after)

    {:ok, expired} = Contract.expire(lease, @t_after)
    cmd_fun = fn "gh", _args, _opts -> {"", 0} end

    assert {:ok, ^lease} = GhAdapter.apply_heartbeat(lease, cmd_fun: cmd_fun)
    assert {:ok, ^released} = GhAdapter.apply_release(released, cmd_fun: cmd_fun)
    assert {:ok, ^expired} = GhAdapter.apply_expire(expired, cmd_fun: cmd_fun)
  end

  test "apply_claim allows re-claim after release and still detects concurrent double-claim" do
    first_claim = claimed_lease("grio-old", "tok-old", @t0)

    {:ok, released} =
      Contract.release(first_claim, %{owner: "grio-old", concurrency_token: "tok-old"}, @t0)

    next_claim = claimed_lease("grio-new", "tok-new", @t0, 1)
    rival_claim = claimed_lease("grio-rival", "tok-rival", @t0, 1)

    reclaim_cmd = fn "gh", args, _opts ->
      case args do
        ["issue", "view", _, "-R", _, "--json", "state,labels,comments"] ->
          {JSON.encode!(%{
             "state" => "OPEN",
             "labels" => [%{"name" => "state:ready"}],
             "comments" => [
               %{"body" => GhAdapter.format_marker(first_claim)},
               %{"body" => GhAdapter.format_marker(released)}
             ]
           }), 0}

        ["issue", "edit" | _] ->
          {"", 0}

        ["issue", "comment" | _] ->
          {"", 0}

        ["issue", "view", _, "-R", _, "--json", "comments"] ->
          {JSON.encode!(%{
             "comments" => [
               %{"body" => GhAdapter.format_marker(first_claim)},
               %{"body" => GhAdapter.format_marker(released)},
               %{"body" => GhAdapter.format_marker(next_claim)}
             ]
           }), 0}
      end
    end

    assert {:ok, ^next_claim} =
             GhAdapter.apply_claim(next_claim, cmd_fun: reclaim_cmd, clock: fn -> @t0 end)

    race_cmd = fn "gh", args, _opts ->
      case args do
        ["issue", "view", _, "-R", _, "--json", "state,labels,comments"] ->
          {JSON.encode!(%{
             "state" => "OPEN",
             "labels" => [%{"name" => "state:ready"}],
             "comments" => [
               %{"body" => GhAdapter.format_marker(first_claim)},
               %{"body" => GhAdapter.format_marker(released)}
             ]
           }), 0}

        ["issue", "edit" | _] ->
          {"", 0}

        ["issue", "comment" | _] ->
          {"", 0}

        ["issue", "view", _, "-R", _, "--json", "comments"] ->
          {JSON.encode!(%{
             "comments" => [
               %{"body" => GhAdapter.format_marker(first_claim)},
               %{"body" => GhAdapter.format_marker(released)},
               %{"body" => GhAdapter.format_marker(rival_claim)},
               %{"body" => GhAdapter.format_marker(next_claim)}
             ]
           }), 0}
      end
    end

    assert {:error, :double_claim_lost} =
             GhAdapter.apply_claim(next_claim, cmd_fun: race_cmd, clock: fn -> @t0 end)
  end
end
