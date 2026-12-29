defmodule Grio.Lease.ContractTest do
  use ExUnit.Case, async: true

  alias Grio.Lease.Contract

  @t0 ~U[2026-12-29 12:00:00Z]
  @t_mid ~U[2026-12-29 12:15:00Z]
  @t_exp ~U[2026-12-29 12:30:00Z]
  @tp "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01"

  # ESC-S-006:AC-1 — plane2_lease/1 lifecycle & fail-closed validation
  test "new_ready, claim, double-claim rejection, and stale-TTL reclaim" do
    assert {:ok, ready} = Contract.new_ready("Xbuka/escarlate", 11, traceparent: @tp)
    assert ready["schema_version"] == "plane2_lease/1"
    assert ready["state"] == "ready"
    assert ready["attempt"] == 0

    assert {:ok, claimed} =
             Contract.claim(
               ready,
               %{owner: "grio-1", branch: "feat/esc-11", ttl_s: 1800, concurrency_token: "tok-a"},
               @t0
             )

    assert claimed["state"] == "claimed"
    assert claimed["attempt"] == 1
    assert claimed["expires_at"] == "2026-12-29T12:30:00Z"

    assert {:error, :already_claimed} =
             Contract.claim(claimed, %{owner: "grio-2", branch: "feat/other"}, @t_mid)

    assert Contract.expired?(claimed, @t_exp)

    assert {:ok, reclaimed} =
             Contract.claim(
               claimed,
               %{owner: "grio-2", branch: "feat/esc-11-r2", concurrency_token: "tok-b"},
               @t_exp
             )

    assert reclaimed["attempt"] == 2
    assert reclaimed["owner"] == "grio-2"
    assert reclaimed["concurrency_token"] == "tok-b"
  end

  test "renew, release, expire, and block enforce holder checks" do
    {:ok, ready} = Contract.new_ready("Xbuka/escarlate", 11)

    {:ok, claimed} =
      Contract.claim(ready, %{owner: "grio-1", branch: "b1", concurrency_token: "tok-1"}, @t0)

    assert {:error, :owner_mismatch} =
             Contract.renew(claimed, %{owner: "other", concurrency_token: "tok-1"}, @t_mid)

    assert {:error, :token_mismatch} =
             Contract.renew(claimed, %{owner: "grio-1", concurrency_token: "wrong"}, @t_mid)

    assert {:ok, renewed} =
             Contract.renew(claimed, %{owner: "grio-1", concurrency_token: "tok-1"}, @t_mid)

    assert renewed["expires_at"] == "2026-12-29T12:45:00Z"
    assert {:error, :not_expired} = Contract.expire(renewed, @t_exp)

    assert {:ok, released} =
             Contract.release(renewed, %{owner: "grio-1", concurrency_token: "tok-1"}, @t_exp)

    assert released["state"] == "released"
    assert released["concurrency_token"] == nil
    assert released["expires_at"] == nil

    assert {:error, :lease_expired} =
             Contract.renew(claimed, %{owner: "grio-1", concurrency_token: "tok-1"}, @t_exp)

    assert {:ok, expired} = Contract.expire(claimed, @t_exp)
    assert expired["state"] == "expired"

    assert {:ok, blocked} = Contract.block(expired, @t_exp)
    assert blocked["state"] == "blocked"

    assert {:error, :lease_blocked} =
             Contract.claim(blocked, %{owner: "grio-1", branch: "b2"}, @t_exp)
  end

  test "validate rejects unknown keys, invalid fields, and incomplete claimed leases" do
    {:ok, ready} = Contract.new_ready("Xbuka/escarlate", 11)

    assert {:error, {:unknown_keys, ["extra"]}} = Contract.validate(Map.put(ready, "extra", true))
    assert {:error, :invalid_repo} = Contract.new_ready("invalid", 1)
    assert {:error, :invalid_issue_number} = Contract.new_ready("Xbuka/escarlate", 0)
    assert {:error, :invalid_ttl_s} = Contract.new_ready("Xbuka/escarlate", 1, ttl_s: 30)

    assert {:error, :invalid_traceparent} =
             Contract.new_ready("Xbuka/escarlate", 1, traceparent: "bad")

    bad_claimed = Map.merge(ready, %{"state" => "claimed", "attempt" => 1})
    assert {:error, :claimed_missing_owner} = Contract.validate(bad_claimed)
  end
end
