defmodule Hugo.ApplicationTest do
  use ExUnit.Case, async: true

  # SPEC-H73:AC-1 — standalone Mix app with zero dependency on hkit or Grio.
  test "application starts and the supervisor is alive" do
    assert Process.whereis(Hugo.Supervisor) != nil
  end

  test "mix.exs declares no path dependency on hkit or Grio" do
    mix_exs = File.read!(Path.join(__DIR__, "../../mix.exs"))

    # The app is named :cavaco; only dependency tuples matter here.
    refute mix_exs =~ "{:hkit"
    refute mix_exs =~ "path:"
  end
end
