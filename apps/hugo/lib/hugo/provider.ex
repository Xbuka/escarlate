defmodule Hugo.Provider do
  @moduledoc """
  OpenAI-compatible chat-completions request/response mapping.

  The HTTP boundary is injected via `opts[:http]` so tests can provide a fake
  function and never hit the network. All public functions have `@spec`.

  Keyless loopback providers (such as `capoeira` on loopback port 8011) omit
  the `authorization` HTTP header instead of sending a blank or `nil` token.

  W3C `traceparent` / `tracestate` headers are propagated across HTTP calls and
  included in every redacted event sent to the injected `:observe` callback.
  """

  @type request :: map()
  @type response :: map()
  @type usage :: %{
          prompt_tokens: non_neg_integer(),
          completion_tokens: non_neg_integer(),
          total_tokens: non_neg_integer()
        }

  @default_model "openrouter/nvidia/nemotron-3-ultra-550b-a55b:free"

  @doc """
  Emits a structured event map for a model call. Default no-op kept for
  backward compatibility; callers inject `:observe` via `opts`.
  """
  @spec emit_event(map()) :: :ok
  def emit_event(_event), do: :ok

  @doc """
  Sends a chat-completions request to an OpenAI-compatible model.

  `request` may contain `:messages`, `:tools`, `:model`, `:traceparent`, `:tracestate`.
  `opts` may contain:
    * `:model` — model name (default: `#{@default_model}`)
    * `:http` — injected HTTP boundary function (1-arity `fn body -> ... end`
      or 2-arity `fn body, meta -> ... end`)
    * `:observe` — callback receiving redacted allowlisted event maps
    * `:traceparent` — W3C traceparent header value
    * `:tracestate` — optional W3C tracestate header value
  """
  @spec chat_completion(request(), keyword()) :: {:ok, response(), usage()} | {:error, String.t()}
  def chat_completion(%{messages: _messages} = request, opts \\ []) do
    model =
      Map.get(request, :model) ||
        Keyword.get(opts, :model, @default_model)

    tools = Map.get(request, :tools, [])
    http = Keyword.get(opts, :http)
    observe = Keyword.get(opts, :observe, fn _event -> :ok end)

    raw_tp =
      Keyword.get(opts, :traceparent) ||
        Map.get(request, :traceparent) ||
        System.get_env("TRACEPARENT")

    {traceparent, trace_id} = Hugo.Trace.ensure_traceparent(raw_tp)

    tracestate =
      Keyword.get(opts, :tracestate) ||
        Map.get(request, :tracestate) ||
        System.get_env("TRACESTATE")

    ctx = %{
      traceparent: traceparent,
      trace_id: trace_id,
      tracestate: tracestate,
      observe: observe
    }

    case Hugo.Secrets.resolve_model(model) do
      {:ok, %{key: key, base_url: base_url, model: api_model} = resolved} ->
        provider = Map.get(resolved, :provider)
        run(key, base_url, api_model, provider, model, request, tools, http, ctx)

      {:error, {:unsupported_provider, name}} ->
        reason = "unsupported provider \"#{name}\": no base URL configured; no request made"
        emit_model_event(ctx, :error, nil, model, %{}, reason)
        {:error, reason}

      {:error, {:local_base_url_not_loopback, url}} ->
        {:error, reason} = Hugo.Secrets.local_url_error(url)
        emit_model_event(ctx, :error, nil, model, %{}, reason)
        {:error, reason}

      {:error, :no_key} ->
        case http do
          nil ->
            {:error, reason} = Hugo.Secrets.no_key_error(nil)
            emit_model_event(ctx, :error, nil, model, %{}, reason)
            {:error, reason}

          _http ->
            {provider, api_model} = Hugo.Secrets.split_model(model)
            run(nil, nil, api_model, provider, model, request, tools, http, ctx)
        end
    end
  end

  defp run(key, base_url, api_model, provider, model, request, tools, http, ctx) do
    meta = %{
      traceparent: ctx.traceparent,
      tracestate: ctx.tracestate,
      base_url: base_url,
      provider: provider
    }

    body =
      %{
        "model" => api_model,
        "messages" => Map.get(request, :messages, [])
      }
      |> maybe_put_tools(tools)

    http_result = invoke_http(http, body, key, base_url, ctx, meta)

    case http_result do
      {:error, reason} ->
        redacted = Hugo.Secrets.redact(reason, key)
        emit_model_event(ctx, :error, provider, model, %{}, redacted)
        {:error, redacted}

      other ->
        {response, usage} =
          case other do
            {:ok, resp, u} -> {resp, u}
            resp when is_map(resp) -> {resp, usage_from(resp)}
          end

        case response do
          %{"choices" => [%{"message" => msg} | _]} ->
            emit_model_event(ctx, :ok, provider, model, usage, nil)
            {:ok, msg, usage}

          %{"error" => %{"message" => msg}} ->
            redacted = Hugo.Secrets.redact(msg, key)
            emit_model_event(ctx, :error, provider, model, usage, redacted)
            {:error, redacted}

          _ ->
            redacted =
              Hugo.Secrets.redact("unexpected response format: #{inspect(response)}", key)

            emit_model_event(ctx, :error, provider, model, usage, redacted)
            {:error, redacted}
        end
    end
  end

  defp invoke_http(nil, body, key, base_url, ctx, _meta) do
    send_to_openai(body, key, base_url, ctx.traceparent, ctx.tracestate)
  end

  defp invoke_http(http, body, _key, _base_url, _ctx, meta) when is_function(http, 2) do
    http.(body, meta)
  end

  defp invoke_http(http, body, _key, _base_url, _ctx, _meta) when is_function(http, 1) do
    http.(body)
  end

  defp maybe_put_tools(body, tools) when is_list(tools) and tools != [] do
    body
    |> Map.put("tools", tools)
    |> Map.put("tool_choice", "auto")
  end

  defp maybe_put_tools(body, _tools), do: body

  defp emit_model_event(ctx, status, provider, model, usage, error) do
    event =
      %{
        name: :model_call,
        status: status,
        trace_id: ctx.trace_id,
        traceparent: ctx.traceparent,
        provider: provider,
        model: model,
        usage: usage,
        allowlisted: [:model, :provider, :usage, :trace_id, :traceparent]
      }
      |> maybe_put_error(error)
      |> Hugo.Redaction.redact()

    _ = emit_event(event)
    safe_observe(ctx.observe, event)
  end

  defp maybe_put_error(event, nil), do: event
  defp maybe_put_error(event, error), do: Map.put(event, :error, error)

  defp safe_observe(observe, event) when is_function(observe, 1) do
    observe.(event)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_observe(_observe, _event), do: :ok

  # Injected boundary: default sends a real OpenAI-compatible request with
  # Erlang :httpc. API keys travel only in headers (omitted on keyless
  # loopback). Tests inject `:hugo_httpc_fun` (or legacy `:cavaco_httpc_fun`).
  @doc false
  @spec httpc_transport() :: function()
  def httpc_transport do
    Process.get(:hugo_httpc_fun) || Process.get(:cavaco_httpc_fun) || (&:httpc.request/4)
  end

  @spec send_to_openai(map(), String.t() | nil, String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, map(), usage()} | {:error, String.t()}
  def send_to_openai(body, key, base_url, traceparent \\ nil, tracestate \\ nil) do
    {tp, _tid} = Hugo.Trace.ensure_traceparent(traceparent)
    request_httpc(key, base_url, body, tp, tracestate)
  end

  defp request_httpc(key, base, body, traceparent, tracestate) do
    url = String.to_charlist(base <> "/chat/completions")

    headers =
      [
        {~c"content-type", ~c"application/json"},
        {~c"traceparent", String.to_charlist(traceparent)}
      ]
      |> maybe_add_auth_header(key)
      |> maybe_add_tracestate_header(tracestate)

    options =
      [
        timeout: 580_000,
        connect_timeout: 60_000
      ]
      |> maybe_add_ssl(base)

    request = {url, headers, ~c"application/json", JSON.encode!(body)}

    case httpc_transport().(:post, request, options, body_format: :binary) do
      {:ok, {{_version, status, _reason}, _headers, resp_body}} ->
        body_text =
          resp_body
          |> :unicode.characters_to_binary(:unicode, :utf8)
          |> case do
            text when is_binary(text) -> text
            {:error, partial, _rest} when is_list(partial) -> to_string(partial)
            other -> to_string(other)
          end

        with {:ok, decoded} when is_map(decoded) <- json_decode(body_text) do
          if status in 200..299 do
            {:ok, decoded, usage_from(decoded)}
          else
            {:error, Hugo.Secrets.redact(provider_error(decoded, status), key)}
          end
        else
          _ ->
            {:error, "unexpected response (HTTP #{status})"}
        end

      {:error, reason} ->
        {:error, Hugo.Secrets.redact("model request failed: " <> inspect(reason), key)}
    end
  end

  defp maybe_add_auth_header(headers, key) when is_binary(key) and byte_size(key) > 0 do
    [{~c"authorization", ~c"Bearer " ++ String.to_charlist(key)} | headers]
  end

  defp maybe_add_auth_header(headers, _key), do: headers

  defp maybe_add_tracestate_header(headers, ts) when is_binary(ts) do
    trimmed = String.trim(ts)

    if trimmed == "",
      do: headers,
      else: headers ++ [{~c"tracestate", String.to_charlist(trimmed)}]
  end

  defp maybe_add_tracestate_header(headers, _ts), do: headers

  defp maybe_add_ssl(options, base) do
    if String.starts_with?(base, "https://") do
      Keyword.put(options, :ssl, ssl_options())
    else
      options
    end
  end

  defp provider_error(decoded, status) do
    msg =
      case decoded do
        %{"error" => %{"message" => msg}} when is_binary(msg) -> msg
        %{"error" => error} when is_binary(error) -> error
        %{"message" => msg} when is_binary(msg) -> msg
        _ -> "request failed"
      end

    Hugo.Secrets.redact(msg) <> " (HTTP #{status})"
  end

  defp json_decode(text) do
    case JSON.decode(text) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> :error
    end
  rescue
    _ ->
      :error
  end

  defp usage_from(%{"usage" => usage}) when is_map(usage) do
    %{
      prompt_tokens: Map.get(usage, "prompt_tokens", 0),
      completion_tokens: Map.get(usage, "completion_tokens", 0),
      total_tokens: Map.get(usage, "total_tokens", 0)
    }
  end

  defp usage_from(_response), do: %{prompt_tokens: 0, completion_tokens: 0, total_tokens: 0}

  defp ssl_options do
    case Application.get_env(:hugo, :httpc_ssl) || Application.get_env(:cavaco, :httpc_ssl) do
      nil ->
        [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          depth: 3,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]

      ssl ->
        ssl
    end
  end
end
