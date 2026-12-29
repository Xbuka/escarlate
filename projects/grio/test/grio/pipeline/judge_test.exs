defmodule Grio.Pipeline.JudgeTest do
  use ExUnit.Case, async: false

  alias Grio.Pipeline.Judge

  @moduletag timeout: 120_000

  # The author of the judged input; the fake judges name a model of another family.
  @author "openrouter/nvidia/nemotron-design"

  # Fake judge commands are real Elixir escripts written at runtime (never bash), so the judge
  # exercises the same argv/stdout path it uses in production.
  setup do
    dir = Path.join(System.tmp_dir!(), "judge_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Writes a runnable escript that prints `json` and exits 0.
  defp json_judge(dir, name, json) do
    script(
      dir,
      name,
      "System.argv() |> List.last() |> File.read!()\nIO.puts(#{inspect(json)})\n"
    )
  end

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/usr/bin/env elixir\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  test "a judge command returning pass yields :pass with source :external", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_pass.exs",
        ~s|{"verdict":"pass","confidence":0.95,"reason":"fake","model":"google/judge-x"}|
      )

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :pass
    assert result.source == :external
    assert result.confidence == 0.95
    assert result.escalated == false
    assert result.reason == "fake"
  end

  test "a judge command returning fail yields :fail, never :pass", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_fail.exs",
        ~s|{"verdict":"fail","confidence":0.95,"reason":"bad","model":"google/judge-x"}|
      )

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :fail
    assert result.source == :external
    assert result.escalated == true
  end

  test "a judge command returning escalate yields :escalate", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_escalate.exs",
        ~s|{"verdict":"escalate","confidence":0.95,"reason":"?","model":"google/judge-x"}|
      )

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :escalate
    assert result.source == :external
    assert result.escalated == true
  end

  test "confidence below the threshold escalates", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_low_confidence.exs",
        ~s|{"verdict":"pass","confidence":0.4,"reason":"unsure","model":"google/judge-x"}|
      )

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :escalate
    assert result.source == :external
    assert result.reason =~ "0.4"
  end

  test "confidence above 1 escalates", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_confidence_above_one.exs",
        ~s|{"verdict":"pass","confidence":5,"reason":"too much","model":"google/judge-x"}|
      )

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :escalate
    assert result.source == :external
    assert result.reason =~ "out of range"
  end

  test "negative confidence escalates", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_negative_confidence.exs",
        ~s|{"verdict":"pass","confidence":-0.1,"reason":"negative","model":"google/judge-x"}|
      )

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :escalate
    assert result.source == :external
    assert result.reason =~ "out of range"
  end

  test "non-numeric confidence escalates", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_nonnumeric_confidence.exs",
        ~s|{"verdict":"pass","confidence":"high","reason":"vague","model":"google/judge-x"}|
      )

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :escalate
    assert result.source == :external
    assert result.reason =~ "missing numeric"
  end

  test "a missing command escalates", %{dir: dir} do
    missing = Path.join(dir, "does_not_exist.exs")
    System.delete_env("WORKSHOP_JUDGE_CMD")

    result = Judge.judge(%{"packet" => "design"}, command: missing)

    assert result.verdict == :escalate
    assert result.escalated == true

    blank = Judge.judge(%{"packet" => "design"}, command: "")

    assert blank.verdict == :escalate
    assert blank.source == :none
    assert blank.reason =~ "no judge command configured"
  end

  test "garbage output escalates", %{dir: dir} do
    script = script(dir, "judge_garbage.exs", "IO.puts(\"not json at all\")\n")

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :escalate
    assert result.source == :external
    assert result.reason =~ "not parsable"
  end

  test "a non-zero judge exit escalates", %{dir: dir} do
    script = script(dir, "judge_crash.exs", "System.halt(3)\n")

    result = Judge.judge(%{"packet" => "design"}, command: script, author_model: @author)

    assert result.verdict == :escalate
    assert result.reason =~ "exited 3"
  end

  test "a timeout escalates and the judge process is killed", %{dir: dir} do
    pid_file = Path.join(dir, "judge_pid")

    script =
      script(
        dir,
        "judge_slow.exs",
        "File.write!(#{inspect(pid_file)}, List.to_string(:os.getpid()) <> \"\\n\")\nProcess.sleep(10_000)\n"
      )

    result =
      Judge.judge(%{"packet" => "design"},
        command: script,
        author_model: @author,
        timeout_ms: 3000
      )

    assert result.verdict == :escalate
    assert result.reason =~ "timed out"

    # Give the VM a moment to write its pid, then confirm the OS process is gone.
    os_pid =
      Enum.find_value(1..100, fn _ ->
        case File.read(pid_file) do
          {:ok, content} ->
            String.trim(content) |> String.to_integer()

          _ ->
            Process.sleep(50)
            nil
        end
      end)

    assert is_integer(os_pid)
    assert gone?(os_pid)
  end

  # `kill -0` works inside the sandbox, where `ps` is blocked and would always look like "gone".
  defp gone?(os_pid) do
    Enum.any?(1..40, fn _ ->
      {_output, code} =
        System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

      if code == 0, do: Process.sleep(50)
      code != 0
    end)
  end

  test "a timeout also kills processes started by the judge", %{dir: dir} do
    pid_file = Path.join(dir, "child_pid")
    script = Path.join(dir, "judge_tree.sh")
    File.write!(script, "#!/bin/sh\nsleep 30 &\necho $! > #{pid_file}\nwait\n")
    File.chmod!(script, 0o755)

    result =
      Judge.judge(%{"packet" => "design"},
        command: script,
        author_model: @author,
        timeout_ms: 1000
      )

    assert result.verdict == :escalate
    assert result.reason =~ "timed out"
    child = pid_file |> File.read!() |> String.trim() |> String.to_integer()
    assert gone?(child)
  end

  test "WORKSHOP_JUDGE_CMD is used when no command is passed", %{dir: dir} do
    script =
      json_judge(
        dir,
        "judge_env.exs",
        ~s|{"verdict":"fail","confidence":0.9,"reason":"e","model":"google/judge-x"}|
      )

    System.put_env("WORKSHOP_JUDGE_CMD", script)

    try do
      result = Judge.judge(%{"packet" => "design"}, author_model: @author)
      assert result.verdict == :fail
      assert result.source == :external
    after
      System.delete_env("WORKSHOP_JUDGE_CMD")
    end
  end

  # --- AH-I002-S07 ------------------------------------------------------------------------

  defp verdict_json(model),
    do: ~s|{"verdict":"pass","confidence":0.9,"reason":"ok"#{model}}|

  test "AH-I002-S07:AC-1 the verdict carries the judge's model; no name or the same or an unknown family escalates",
       %{dir: dir} do
    named = json_judge(dir, "named.exs", verdict_json(~s|,"model":"google/judge-x"|))
    ok = Judge.judge(%{}, command: named, author_model: "openrouter/nvidia/a")
    assert %{verdict: :pass, model: "google/judge-x", escalated: false} = ok

    nameless = json_judge(dir, "nameless.exs", verdict_json(""))
    no_name = Judge.judge(%{}, command: nameless, author_model: "nvidia/a")
    assert no_name.verdict == :escalate and no_name.reason =~ "does not name its model"

    same = json_judge(dir, "same.exs", verdict_json(~s|,"model":"openrouter/nvidia/judge"|))

    for author <- ["nvidia/a", "openrouter/nvidia/a"] do
      result = Judge.judge(%{}, command: same, author_model: author)
      assert result.verdict == :escalate and result.reason =~ "same family (nvidia)"
      assert result.model == "openrouter/nvidia/judge"
    end

    bare = json_judge(dir, "bare.exs", verdict_json(~s|,"model":"judge"|))
    assert Judge.judge(%{}, command: bare, author_model: "nvidia/a").reason =~ "no known family"
    assert Judge.judge(%{}, command: named, author_model: "nvidia").reason =~ "no known family"
    assert Judge.judge(%{}, command: named).verdict == :escalate
  end

  test "AH-I002-S07:AC-3 a valid verdict survives noise on stderr", %{dir: dir} do
    noisy =
      script(
        dir,
        "noisy.exs",
        "IO.puts(:stderr, \"Resolved 3 packages\")\nIO.puts(#{inspect(verdict_json(~s|,"model":"google/judge-x"|))})\n"
      )

    assert %{verdict: :pass} = Judge.judge(%{}, command: noisy, author_model: @author)
  end

  test "AH-I002-S07:AC-3 failure reasons hold the last stderr line, at most 500 chars, no key",
       %{dir: dir} do
    planted = "planted-env-key-7Qz9"
    System.put_env("OPENAI_API_KEY", planted)

    try do
      long = String.duplicate("x", 900)

      crash =
        script(
          dir,
          "crash.exs",
          "IO.puts(:stderr, \"first line\")\nIO.puts(:stderr, \"boom key=#{planted} sk-ABCDEFGH123 #{long}\")\nSystem.halt(4)\n"
        )

      garbage =
        script(
          dir,
          "garbage.exs",
          "IO.puts(:stderr, \"warn #{planted}\")\nIO.puts(\"not json\")\n"
        )

      slow = Path.join(dir, "slow.sh")
      File.write!(slow, "#!/bin/sh\necho \"still thinking #{planted}\" >&2\nsleep 30\n")
      File.chmod!(slow, 0o755)

      for {cmd, opts, want} <- [
            {crash, [], "exited 4; stderr: boom"},
            {garbage, [], "not parsable as JSON; stderr: warn"},
            {slow, [timeout_ms: 1500], "timed out after 1500ms; stderr: still thinking"}
          ] do
        result = Judge.judge(%{}, [command: cmd, author_model: @author] ++ opts)
        assert result.verdict == :escalate
        assert result.reason =~ want
        assert String.length(result.reason) <= 500
        refute result.reason =~ planted
        refute result.reason =~ "sk-ABCDEFGH123"
        refute result.reason =~ "first line"
      end
    after
      System.delete_env("OPENAI_API_KEY")
    end
  end

  # ESC-S-007:AC-4 — GRIO_JUDGE_CMD precedence and fail-closed calibration_mode/1
  test "GRIO_JUDGE_CMD takes precedence over WORKSHOP_JUDGE_CMD", %{dir: dir} do
    grio_cmd =
      json_judge(
        dir,
        "grio_judge.exs",
        ~s|{"verdict":"pass","confidence":0.95,"reason":"grio","model":"google/judge-x"}|
      )

    legacy_cmd =
      json_judge(
        dir,
        "legacy_judge.exs",
        ~s|{"verdict":"fail","confidence":0.95,"reason":"legacy","model":"google/judge-x"}|
      )

    System.put_env("GRIO_JUDGE_CMD", grio_cmd)
    System.put_env("WORKSHOP_JUDGE_CMD", legacy_cmd)

    try do
      result = Judge.judge(%{"packet" => "design"}, author_model: @author)
      assert result.verdict == :pass
      assert result.reason == "grio"
    after
      System.delete_env("GRIO_JUDGE_CMD")
      System.delete_env("WORKSHOP_JUDGE_CMD")
    end
  end

  test "calibration_mode/1 and judge_with_calibration/2 fail closed to advisory", %{dir: dir} do
    pass_cmd =
      json_judge(
        dir,
        "cal_pass.exs",
        ~s|{"verdict":"pass","confidence":0.95,"reason":"ok","model":"google/judge-x"}|
      )

    valid_cal = %{
      "schema_version" => "judge_calibration/1",
      "gating_eligible" => true,
      "judge_under_classification" => 0,
      "human_signed_off" => true,
      "verdict" => "PASS"
    }

    assert {:gating, ^valid_cal} = Judge.calibration_mode(valid_cal)
    assert {:advisory, _} = Judge.calibration_mode(nil)

    assert {:advisory, _} =
             Judge.calibration_mode(Map.put(valid_cal, "judge_under_classification", 1))

    assert {:advisory, _} = Judge.calibration_mode(Map.put(valid_cal, "human_signed_off", false))
    assert {:advisory, _} = Judge.calibration_mode(Map.put(valid_cal, "gating_eligible", false))
    assert {:advisory, _} = Judge.calibration_mode(Map.put(valid_cal, "verdict", "FAIL"))

    adv_res =
      Judge.judge_with_calibration(%{"packet" => "p"},
        command: pass_cmd,
        author_model: @author,
        calibration: Map.put(valid_cal, "human_signed_off", false)
      )

    assert adv_res.verdict == :pass
    assert adv_res.mode == :advisory
    assert adv_res.gating_allowed == false

    gating_res =
      Judge.judge_with_calibration(%{"packet" => "p"},
        command: pass_cmd,
        author_model: @author,
        calibration: valid_cal
      )

    assert gating_res.verdict == :pass
    assert gating_res.mode == :gating
    assert gating_res.gating_allowed == true
  end
end
