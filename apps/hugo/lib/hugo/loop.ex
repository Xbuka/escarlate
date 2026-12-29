defmodule Hugo.Loop do
  @moduledoc """
  Bounded step loop with tool-call dispatch, near-limit final answer nudge,
  W3C traceparent propagation, and usage accumulation.

  Returns `{:ok, final_text, steps, tool_names, new_messages, usage}`, or
  `{:error, reason}` with the provider's text when a call fails, or
  `{:error, {:empty_answer, %{reasoning: boolean()}}}` when the final message has
  no text (missing, null, empty or blank `content`). `reasoning` says whether the
  message carried reasoning text; that text itself is never returned or logged.
  """

  @default_max_steps 32
  @near_limit_threshold 3
  @default_model "openrouter/nvidia/nemotron-3-ultra-550b-a55b:free"

  @type step :: non_neg_integer()
  @type tool_name :: String.t()
  @type tool_names :: [tool_name()]
  @type usage_map :: %{
          prompt_tokens: non_neg_integer(),
          completion_tokens: non_neg_integer(),
          total_tokens: non_neg_integer()
        }

  @doc """
  Runs a bounded step loop with tool-call dispatch.

  Recognised `opts`:
    * `:max_steps` — maximum number of steps (default: 32)
    * `:model` — model name for provider calls and event tags
    * `:observe` — callback invoked with redacted structured events
    * `:http` — injected HTTP boundary (see `Hugo.Provider`)
    * `:tool_executor` — 3-arity `(name, args, ctx)` function (default: `&Hugo.Tools.execute/3`)
    * `:traceparent` — W3C traceparent header propagated to all model calls and events
  """
  @spec run([map()], [map()], map(), keyword()) ::
          {:ok, String.t(), step(), tool_names(), [map()], usage_map()}
          | {:error, String.t() | {:empty_answer, %{reasoning: boolean()}}}
  def run(messages, tools, ctx, opts \\ []) do
    max_steps = Keyword.get(opts, :max_steps, @default_max_steps)
    model = Keyword.get(opts, :model, @default_model)
    observe = Keyword.get(opts, :observe, fn _event -> :ok end)
    tool_executor = Keyword.get(opts, :tool_executor, &Hugo.Tools.execute/3)

    raw_tp =
      Keyword.get(opts, :traceparent) ||
        Map.get(ctx, :traceparent) ||
        Map.get(ctx, "traceparent") ||
        System.get_env("TRACEPARENT")

    {traceparent, trace_id} = Hugo.Trace.ensure_traceparent(raw_tp)
    call_opts = Keyword.put(opts, :traceparent, traceparent)

    state = %{
      model: model,
      observe: observe,
      tool_executor: tool_executor,
      traceparent: traceparent,
      trace_id: trace_id,
      max_steps: max_steps
    }

    loop(messages, tools, ctx, call_opts, state, 0, [], %{})
  end

  defp loop(messages, tools, ctx, call_opts, state, step, acc_tools, acc_usage) do
    if step >= state.max_steps do
      final_messages =
        messages ++
          [
            %{
              "role" => "system",
              "content" =>
                "Step limit reached. Do not call tools. Reply now with a concise final answer."
            }
          ]

      case Hugo.Provider.chat_completion(%{messages: final_messages, tools: []}, call_opts) do
        {:ok, msg, usage} ->
          with {:ok, text} <- final_text(msg) do
            emit_final_event(state, text, step)

            {:ok, text, step + 1, acc_tools,
             final_messages ++ [%{"role" => "assistant", "content" => text}],
             add_usage(acc_usage, usage)}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      near_limit = step >= state.max_steps - @near_limit_threshold and step > 0
      step_messages = maybe_add_nudge(messages, near_limit)
      step_tools = if near_limit, do: [], else: tools

      emit_model_event(state, :inprogress, step)

      case Hugo.Provider.chat_completion(
             %{messages: step_messages, tools: step_tools},
             call_opts
           ) do
        {:ok, %{"tool_calls" => tool_calls} = msg, usage}
        when is_list(tool_calls) and tool_calls != [] ->
          acc_usage = add_usage(acc_usage, usage)

          assistant_msg = %{
            "role" => "assistant",
            "content" => Map.get(msg, "content"),
            "tool_calls" => tool_calls
          }

          {tool_msgs, tool_names} = execute_tools(tool_calls, ctx, state, step)
          updated_messages = messages ++ [assistant_msg | tool_msgs]

          loop(
            updated_messages,
            tools,
            ctx,
            call_opts,
            state,
            step + 1,
            acc_tools ++ tool_names,
            acc_usage
          )

        {:ok, msg, usage} ->
          acc_usage = add_usage(acc_usage, usage)

          with {:ok, text} <- final_text(msg) do
            emit_final_event(state, text, step)

            {:ok, text, step + 1, acc_tools,
             messages ++ [%{"role" => "assistant", "content" => text}], acc_usage}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp maybe_add_nudge(messages, true) do
    messages ++
      [
        %{
          "role" => "system",
          "content" =>
            "You have few steps left. Do not call more tools. Reply with a final answer now."
        }
      ]
  end

  defp maybe_add_nudge(messages, false), do: messages

  defp execute_tools(tool_calls, ctx, state, step) do
    Enum.reduce(tool_calls, {[], []}, fn tc, {msgs, names} ->
      func = Map.get(tc, "function", %{})
      name = func |> Map.get("name", "") |> to_string() |> String.trim()
      args = decode_args(Map.get(func, "arguments", "{}"))

      emit_tool_call_event(state, name, step)

      result_str =
        case safe_execute_tool(state.tool_executor, name, args, ctx) do
          {:ok, value} -> encode_tool_result(value)
          {:error, error_msg} -> JSON.encode!(%{"error" => to_string(error_msg)})
        end

      tool_msg = %{
        "role" => "tool",
        "tool_call_id" => Map.get(tc, "id"),
        "content" => result_str
      }

      {msgs ++ [tool_msg], names ++ [name]}
    end)
  end

  defp decode_args(args) when is_map(args), do: args

  defp decode_args(args) when is_binary(args) do
    case JSON.decode(args) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{"error" => "invalid tool arguments"}
    end
  end

  defp decode_args(_args), do: %{"error" => "invalid tool arguments"}

  defp safe_execute_tool(executor, name, args, ctx) do
    case executor.(name, args, ctx) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
      other -> {:ok, other}
    end
  rescue
    e -> {:error, "tool crashed: #{Exception.message(e)}"}
  catch
    kind, reason -> {:error, "tool crashed: #{kind}: #{inspect(reason)}"}
  end

  defp encode_tool_result(value) when is_binary(value), do: value

  defp encode_tool_result(value) when is_map(value) or is_list(value) do
    JSON.encode!(value)
  end

  defp encode_tool_result(value), do: inspect(value)

  defp emit_model_event(state, status, step) do
    emit(state, %{
      name: :model_call,
      status: status,
      model: state.model,
      step: step,
      trace_id: state.trace_id,
      traceparent: state.traceparent
    })
  end

  defp emit_tool_call_event(state, name, step) do
    emit(state, %{
      name: :tool_call,
      tool_name: name,
      step: step,
      trace_id: state.trace_id,
      traceparent: state.traceparent
    })
  end

  defp emit_final_event(state, text, step) do
    emit(state, %{
      name: :final_answer,
      content_length: byte_size(text),
      step: step,
      trace_id: state.trace_id,
      traceparent: state.traceparent
    })
  end

  defp emit(state, event) do
    redacted = Hugo.Redaction.redact(event)
    _ = Hugo.Provider.emit_event(redacted)
    safe_observe(state.observe, redacted)
  end

  defp safe_observe(observe, event) when is_function(observe, 1) do
    observe.(event)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_observe(_observe, _event), do: :ok

  # The final answer is the message's text; a missing, null, empty or blank
  # `content` is an empty answer, not a success. Reasoning text is only detected.
  defp final_text(msg) do
    case Map.get(msg, "content") do
      content when is_binary(content) ->
        if String.trim(content) == "", do: empty_answer(msg), else: {:ok, content}

      _ ->
        empty_answer(msg)
    end
  end

  defp empty_answer(msg) do
    reasoning = Enum.any?(["reasoning_content", "reasoning"], &non_blank?(Map.get(msg, &1)))
    {:error, {:empty_answer, %{reasoning: reasoning}}}
  end

  defp non_blank?(text) when is_binary(text), do: String.trim(text) != ""
  defp non_blank?(_), do: false

  defp add_usage(acc, usage) when is_map(usage) do
    %{
      prompt_tokens: Map.get(acc, :prompt_tokens, 0) + Map.get(usage, :prompt_tokens, 0),
      completion_tokens:
        Map.get(acc, :completion_tokens, 0) + Map.get(usage, :completion_tokens, 0),
      total_tokens: Map.get(acc, :total_tokens, 0) + Map.get(usage, :total_tokens, 0)
    }
  end

  defp add_usage(acc, _), do: acc
end
