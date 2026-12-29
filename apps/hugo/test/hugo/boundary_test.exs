defmodule Hugo.BoundaryTest do
  use ExUnit.Case, async: true

  # ESC-S-005:AC-4 — strict ADR-003 open-closed boundary inside apps/hugo
  test "hugo has zero runtime dependencies" do
    assert Hugo.MixProject.project()[:deps] == []
  end

  test "apps/hugo/lib contains zero grio, chapeleira, hkit, ollama, or self-learning references" do
    lib_dir = Path.expand("../../lib", __DIR__)
    files = Path.wildcard(Path.join(lib_dir, "**/*.ex"))
    assert files != []

    forbidden = ~r/\b(?:grio|chapeleira|hkit|ollama|autoresearch|self_learn)\b/i

    for file <- files do
      content = File.read!(file)
      refute Regex.match?(forbidden, content), "forbidden reference found in #{file}"
    end
  end

  test "Hugo.Trace strictly validates W3C traceparent format and rejects all-zero ids" do
    valid = "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01"

    assert {:ok, %{trace_id: "0123456789abcdef0123456789abcdef"}} =
             Hugo.Trace.parse_traceparent(valid)

    assert {^valid, "0123456789abcdef0123456789abcdef"} = Hugo.Trace.ensure_traceparent(valid)

    for bad <- [
          nil,
          "",
          "invalid",
          "01-0123456789abcdef0123456789abcdef-0123456789abcdef-01",
          "00-00000000000000000000000000000000-0123456789abcdef-01",
          "00-0123456789abcdef0123456789abcdef-0000000000000000-01",
          "00-ZZZZ456789abcdef0123456789abcdef-0123456789abcdef-01",
          "00-0123456789abcdef-0123456789abcdef-01"
        ] do
      assert {:error, :invalid_traceparent} = Hugo.Trace.parse_traceparent(bad)
      {generated, tid} = Hugo.Trace.ensure_traceparent(bad)
      assert {:ok, %{trace_id: ^tid}} = Hugo.Trace.parse_traceparent(generated)
    end
  end
end
