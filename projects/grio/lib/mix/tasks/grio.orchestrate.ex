defmodule Mix.Tasks.Grio.Orchestrate do
  use Mix.Task

  @shortdoc "Run the Grio orchestrator on a prompt"

  def run(args) do
    {opts, _, _} =
      OptionParser.parse(args, strict: [prompt: :string, workdir: :string, model: :string])

    prompt = Keyword.get(opts, :prompt, "Say hello")
    workdir = Keyword.get(opts, :workdir, System.tmp_dir!())
    model = Keyword.get(opts, :model, "openai/gpt-4o-mini")

    # Start application (EventLog, etc.)
    {:ok, _} = Application.ensure_all_started(:grio)

    {:ok, orch} = Grio.Orchestrator.start_link(event_log: Grio.State.EventLog)

    spec = %{prompt: prompt, workdir: workdir, model: model}
    cursor = length(Grio.Orchestrator.inbox(0, orch))
    task_id = Grio.Orchestrator.submit(spec, orch)
    IO.puts("Submitted #{task_id}")

    # Wait for completion via inbox
    msgs = Grio.Orchestrator.wait_task(task_id, cursor, 300_000, orch)
    IO.puts("Inbox: #{inspect(msgs)}")
  end
end
