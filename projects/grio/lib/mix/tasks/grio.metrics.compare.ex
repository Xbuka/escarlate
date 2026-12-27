defmodule Mix.Tasks.Grio.Metrics.Compare do
  use Mix.Task

  @shortdoc "Compare two agent run record files"

  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [a: :string, b: :string])
    a = Keyword.get(opts, :a, ".storage/agent_runs.jsonl")
    b = Keyword.get(opts, :b, ".storage/agent_runs.jsonl")
    IO.puts(JSON.encode!(Grio.Agent.compare(a, b)))
  end
end
