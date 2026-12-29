defmodule Grio.Lease.Adapters.GhAdapter do
  @moduledoc """
  GitHub CLI (`gh`) adapter for `Grio.Lease.Port`.

  Claims issues by adding `state:claimed`, removing `state:ready`, posting a
  structured `boiuna:plane2_lease/1` marker comment, and performing a
  post-write read-back check so only the chronologically first active claim
  wins (`{:error, :double_claim_lost}` on race).
  """

  @behaviour Grio.Lease.Port

  alias Grio.Lease.Contract

  @marker_prefix "boiuna:plane2_lease/1"
  @marker_regex ~r/<!--\s*boiuna:plane2_lease\/1\s+(\{[^\n]*\})\s*-->/

  @impl true
  def fetch_state(repo, issue_number, opts \\ []) do
    with {:ok, data} <- view_issue(repo, issue_number, "state,labels,comments", opts),
         :ok <- ensure_open(data) do
      if blocked_label?(data) do
        now = clock(opts).()
        base = latest_valid_lease(data) || elem(Contract.new_ready(repo, issue_number), 1)
        Contract.block(base, now)
      else
        case latest_valid_lease(data) do
          nil -> Contract.new_ready(repo, issue_number)
          lease -> {:ok, lease}
        end
      end
    end
  end

  @impl true
  def apply_claim(lease, opts \\ []) do
    repo = lease["repo"]
    issue_number = lease["issue_number"]
    now = clock(opts).()

    with {:ok, _validated} <- Contract.validate(lease),
         {:ok, data} <- view_issue(repo, issue_number, "state,labels,comments", opts),
         :ok <- ensure_open(data),
         :ok <- ensure_unblocked(data),
         :ok <- ensure_no_other_active_claim(data, lease["concurrency_token"], now),
         :ok <- edit_labels(repo, issue_number, ["state:claimed"], ["state:ready"], opts),
         :ok <- post_marker(repo, issue_number, lease, opts),
         {:ok, after_data} <- view_issue(repo, issue_number, "comments", opts) do
      verify_single_winner(after_data, lease["concurrency_token"], now)
    end
  end

  @impl true
  def apply_heartbeat(lease, opts \\ []) do
    with {:ok, validated} <- Contract.validate(lease),
         :ok <- post_marker(validated["repo"], validated["issue_number"], validated, opts) do
      {:ok, validated}
    end
  end

  @impl true
  def apply_release(lease, opts \\ []) do
    with {:ok, validated} <- Contract.validate(lease),
         :ok <-
           edit_labels(
             validated["repo"],
             validated["issue_number"],
             ["state:ready"],
             ["state:claimed"],
             opts
           ),
         :ok <- post_marker(validated["repo"], validated["issue_number"], validated, opts) do
      {:ok, validated}
    end
  end

  @impl true
  def apply_expire(lease, opts \\ []) do
    with {:ok, validated} <- Contract.validate(lease),
         :ok <-
           edit_labels(
             validated["repo"],
             validated["issue_number"],
             ["state:ready"],
             ["state:claimed"],
             opts
           ),
         :ok <- post_marker(validated["repo"], validated["issue_number"], validated, opts) do
      {:ok, validated}
    end
  end

  @doc "Formats a lease map as a GitHub marker comment."
  @spec format_marker(Contract.lease()) :: String.t()
  def format_marker(lease) do
    "<!-- #{@marker_prefix} #{JSON.encode!(lease)} -->"
  end

  defp view_issue(repo, issue_number, fields, opts) do
    args = ["issue", "view", Integer.to_string(issue_number), "-R", repo, "--json", fields]

    case run_gh(args, opts) do
      {:ok, out} ->
        case JSON.decode(out) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> {:error, :invalid_gh_json}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp edit_labels(repo, issue_number, add_labels, remove_labels, opts) do
    add_args = Enum.flat_map(add_labels, &["--add-label", &1])
    rm_args = Enum.flat_map(remove_labels, &["--remove-label", &1])
    args = ["issue", "edit", Integer.to_string(issue_number), "-R", repo] ++ add_args ++ rm_args

    case run_gh(args, opts) do
      {:ok, _out} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp post_marker(repo, issue_number, lease, opts) do
    args = [
      "issue",
      "comment",
      Integer.to_string(issue_number),
      "-R",
      repo,
      "--body",
      format_marker(lease)
    ]

    case run_gh(args, opts) do
      {:ok, _out} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_open(%{"state" => "OPEN"}), do: :ok
  defp ensure_open(_), do: {:error, :issue_closed}

  defp ensure_unblocked(data) do
    if blocked_label?(data), do: {:error, :lease_blocked}, else: :ok
  end

  defp blocked_label?(%{"labels" => labels}) when is_list(labels) do
    Enum.any?(labels, fn
      %{"name" => "state:blocked"} -> true
      "state:blocked" -> true
      _ -> false
    end)
  end

  defp blocked_label?(_), do: false

  defp ensure_no_other_active_claim(data, our_token, now) do
    case active_claims(data, now) do
      [] ->
        :ok

      [first | _] ->
        if first["concurrency_token"] == our_token, do: :ok, else: {:error, :already_claimed}
    end
  end

  defp verify_single_winner(after_data, our_token, now) do
    case active_claims(after_data, now) do
      [] ->
        {:error, :claim_readback_missing}

      [winner | _] ->
        if winner["concurrency_token"] == our_token do
          {:ok, winner}
        else
          {:error, :double_claim_lost}
        end
    end
  end

  defp active_claims(data, now) do
    data
    |> parse_marker_leases()
    |> Enum.reduce([], fn lease, acc ->
      case lease["state"] do
        "claimed" ->
          if Contract.expired?(lease, now), do: acc, else: acc ++ [lease]

        state when state in ["released", "expired", "blocked"] ->
          []

        _ ->
          acc
      end
    end)
  end

  defp latest_valid_lease(data) do
    data |> parse_marker_leases() |> List.last()
  end

  defp parse_marker_leases(%{"comments" => comments}) when is_list(comments) do
    Enum.flat_map(comments, fn comment ->
      body = if is_map(comment), do: Map.get(comment, "body", ""), else: ""

      case Regex.run(@marker_regex, to_string(body)) do
        [_, json_str] ->
          with {:ok, decoded} when is_map(decoded) <- JSON.decode(json_str),
               {:ok, valid} <- Contract.validate(decoded) do
            [valid]
          else
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  defp parse_marker_leases(_), do: []

  defp run_gh(args, opts) do
    cmd_fun = Keyword.get(opts, :cmd_fun, &System.cmd/3)

    case cmd_fun.("gh", args, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, code} -> {:error, {:gh_failed, code, String.slice(to_string(out), 0, 300)}}
    end
  end

  defp clock(opts), do: Keyword.get(opts, :clock, &DateTime.utc_now/0)
end
