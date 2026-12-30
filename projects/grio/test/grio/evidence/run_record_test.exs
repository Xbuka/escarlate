defmodule Grio.Evidence.RunRecordTest do
  use ExUnit.Case, async: true

  alias Grio.Evidence.RunRecord

  @sha "a40f1e74bacfcddc6e266a4d820efafd16ff8afb"
  @art_hash String.duplicate("a", 64)

  # ESC-S-007:AC-3 — canonical run_record/1 emission and fail-closed validation
  test "builds zero-cost capoeira record, chained retry lineage, and writes JSON file" do
    assert {:ok, parent_rec} =
             RunRecord.build(%{
               repo: "escarlate",
               sha: @sha,
               workflow: "local",
               attempt: 1,
               provider: "capoeira",
               model: "qwen4-35b-a3b",
               started_at: "2026-12-29T12:00:00Z",
               finished_at: "2026-12-29T12:00:02Z",
               cost: %{tokens_in: 120, tokens_out: 40, latency_s: 1.5},
               acceptance: %{command: "mix test", exit_code: 1},
               acceptance_output: "1 failure",
               verdict: "fail",
               cache_mode: "off",
               artifacts: [%{path: "AGENTS.md", sha256: @art_hash}]
             })

    assert parent_rec["schema_version"] == "run_record/1"
    assert parent_rec["record_id"] == "run-a40f1e74bacf-1"
    assert parent_rec["cost"]["usd"] == +0.0
    assert String.length(parent_rec["acceptance"]["sha256"]) == 64

    assert {:ok, child_rec} =
             RunRecord.build(%{
               repo: "escarlate",
               sha: @sha,
               attempt: 2,
               provider: "capoeira",
               model: "qwen4-35b-a3b",
               started_at: "2026-12-29T12:00:03Z",
               finished_at: "2026-12-29T12:00:05Z",
               cost: %{tokens_in: 150, tokens_out: 30, usd: 0.0},
               acceptance: %{command: "mix test", exit_code: 0},
               acceptance_output: "ok",
               verdict: "pass",
               parent_record_id: parent_rec["record_id"],
               artifacts: []
             })

    assert child_rec["parent_record_id"] == parent_rec["record_id"]

    tmp_path = Path.join(System.tmp_dir!(), "grio_rr_#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(tmp_path) end)
    assert {:ok, ^tmp_path} = RunRecord.write_file(child_rec, tmp_path)
    assert {:ok, decoded} = tmp_path |> File.read!() |> JSON.decode()
    assert decoded["record_id"] == "run-a40f1e74bacf-2"
  end

  test "keeps an unmeasured usd as null for a metered provider" do
    params = %{
      repo: "escarlate",
      sha: @sha,
      provider: "openrouter",
      model: "openrouter/some-model",
      cost: %{tokens_in: 10, tokens_out: 5},
      acceptance: %{command: "mix test", exit_code: 0},
      acceptance_output: "ok",
      verdict: "pass"
    }

    assert {:ok, record} = RunRecord.build(params)
    assert Map.fetch!(record["cost"], "usd") == nil

    omitted = Map.update!(record, "cost", &Map.delete(&1, "usd"))
    assert {:error, {:missing_cost_keys, ["usd"]}} = RunRecord.validate(omitted)
  end

  test "rejects invalid sha, record_id, negative cost, and unknown keys" do
    {:ok, valid} =
      RunRecord.build(%{
        repo: "escarlate",
        sha: @sha,
        attempt: 1,
        provider: "none",
        model: "none",
        started_at: nil,
        finished_at: nil,
        cost: %{tokens_in: 0, tokens_out: 0},
        acceptance: %{command: "true", exit_code: 0},
        acceptance_output: "",
        verdict: "pass",
        artifacts: []
      })

    assert {:error, {:unknown_keys, ["extra"]}} = RunRecord.validate(Map.put(valid, "extra", 1))
    assert {:error, :invalid_sha} = RunRecord.validate(Map.put(valid, "sha", "BAD"))
    assert {:error, :invalid_record_id} = RunRecord.validate(Map.put(valid, "record_id", "bad"))

    assert {:error, :invalid_tokens_in} =
             RunRecord.validate(put_in(valid["cost"]["tokens_in"], -1))
  end
end
