defmodule Grio.ApplicationTest do
  use ExUnit.Case

  # SPEC-H62:AC-8 — First vertical slice: application starts and supervisor is alive
  test "application starts and supervisor is alive" do
    assert Process.whereis(Grio.Supervisor) != nil
  end
end
