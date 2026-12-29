defmodule Hugo.ProviderTest do
  use ExUnit.Case, async: false

  describe "Hugo.Provider" do
    # SPEC-H73:AC-1 — pure functions, no network
    # SPEC-H73:AC-5 — observability hooks

    test "chat_completion with fake http never hits the network" do
      fake_http = fn
        _body ->
          %{
            "choices" => [
              %{
                "message" => %{
                  "role" => "assistant",
                  "content" => "Hello!",
                  "tool_calls" => []
                }
              }
            ],
            "usage" => %{
              "prompt_tokens" => 10,
              "completion_tokens" => 20,
              "total_tokens" => 30
            }
          }
      end

      {:ok, response, usage} =
        Elixir.Hugo.Provider.chat_completion(
          %{messages: [%{"role" => "user", "content" => "Hi"}]},
          http: fake_http
        )

      assert response["content"] == "Hello!"
      assert usage.prompt_tokens == 10
      assert usage.completion_tokens == 20
      assert usage.total_tokens == 30
    end

    test "chat_completion returns error from fake http" do
      fake_http = fn _ ->
        {:error, "model unavailable"}
      end

      assert {
               :error,
               "model unavailable"
             } =
               Elixir.Hugo.Provider.chat_completion(
                 %{messages: [%{"role" => "user", "content" => "Hi"}]},
                 http: fake_http
               )
    end

    test "chat_completion sends stripped api_model id in request body" do
      fake_http = fn body ->
        assert body["model"] == "qwen/qwen4-35b-a3b"
        send(self(), {:body, body})

        %{
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        }
      end

      System.put_env("OPENAI_API_KEY", "nvapi-test-1234567890")

      try do
        {:ok, _response, _usage} =
          Elixir.Hugo.Provider.chat_completion(
            %{messages: [%{"role" => "user", "content" => "Hi"}]},
            http: fake_http,
            model: "nvidia/qwen/qwen4-35b-a3b"
          )

        assert_receive {:body, body} when is_map(body), 1000
      after
        Process.delete(:cavaco_httpc_fun)
        System.delete_env("OPENAI_API_KEY")
      end
    end

    test "chat_completion handles a real NIM-shaped :httpc response" do
      # NVIDIA NIM reply: charlist body, content null with text in
      # "reasoning_content".
      nim_body =
        ~s({"choices":[{"message":{"role":"assistant","content":null,"reasoning_content":"ok"}}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}})

      Process.put(:cavaco_httpc_fun, fn _method, _request, _options, _opts ->
        {:ok,
         {{~c"HTTP/1.1", 200, ~c"OK"}, [{~c"content-type", ~c"application/json"}],
          String.to_charlist(nim_body)}}
      end)

      System.put_env("OPENAI_API_KEY", "nvapi-test-1234567890")

      try do
        assert {:ok, msg, usage} =
                 Elixir.Hugo.Provider.chat_completion(%{
                   messages: [%{"role" => "user", "content" => "Reply with exactly: ok"}]
                 })

        assert msg["content"] == nil
        assert msg["reasoning_content"] == "ok"
        assert usage.total_tokens == 5
      after
        Process.delete(:cavaco_httpc_fun)
        System.delete_env("OPENAI_API_KEY")
      end
    end

    test "chat_completion maps a non-2xx reply to a redacted provider error" do
      err_body = ~s({"error":{"message":"User not found. sk-abcdef1234567890"}})

      Process.put(:cavaco_httpc_fun, fn _method, _request, _options, _opts ->
        {:ok,
         {{~c"HTTP/1.1", 401, ~c"Unauthorized"}, [{~c"content-type", ~c"application/json"}],
          err_body}}
      end)

      System.put_env("OPENAI_API_KEY", "sk-abcdef1234567890")

      try do
        assert {:error, reason} =
                 Elixir.Hugo.Provider.chat_completion(%{
                   messages: [%{"role" => "user", "content" => "Hi"}]
                 })

        assert reason =~ "(HTTP 401)"
        refute reason =~ "sk-abcdef1234567890"
      after
        Process.delete(:cavaco_httpc_fun)
        System.delete_env("OPENAI_API_KEY")
      end
    end

    test "emit_event defaults to no-op" do
      assert Elixir.Hugo.Provider.emit_event(:ok) == :ok
    end

    test "chat_completion redacts arbitrary key from fake upstream error body" do
      arbitrary_key = "zz-ARBITRARY-SECRET-123456"
      _err_body = ~s({"error":{"message":"User not found. #{arbitrary_key}"}})

      fake_http = fn _ ->
        %{"error" => %{"message" => "User not found. #{arbitrary_key}"}}
      end

      System.put_env("OPENAI_API_KEY", arbitrary_key)

      try do
        logs =
          ExUnit.CaptureLog.capture_log(fn ->
            {:error, reason} =
              Elixir.Hugo.Provider.chat_completion(
                %{messages: [%{"role" => "user", "content" => "Hi"}]},
                http: fake_http,
                model: "openrouter/test-model"
              )

            Process.put(:cavaco_test_reason, reason)
          end)

        reason = Process.get(:cavaco_test_reason)

        refute reason =~ arbitrary_key
        assert reason =~ "[REDACTED]"
        refute logs =~ arbitrary_key
      after
        System.delete_env("OPENAI_API_KEY")
      end
    end

    test "chat_completion unsupported provider returns error without calling http seam" do
      arbitrary_key = "zz-ARBITRARY-SECRET-123456"

      fake_http = fn _ ->
        send(self(), :called)
        %{choices: []}
      end

      assert {:error, reason} =
               Elixir.Hugo.Provider.chat_completion(
                 %{messages: [%{"role" => "user", "content" => "Hi"}]},
                 http: fake_http,
                 model: "opencode/some-model"
               )

      assert reason =~ "unsupported provider"
      refute reason =~ arbitrary_key
      # no key value present, so no redaction marker needed
      refute reason =~ "[REDACTED]"

      refute_receive :called, 500
    end

    test "emit_event with observe callback invokes redacted callback and survives raise" do
      parent = self()

      observe = fn event ->
        send(parent, {:observed, event})
        :ok
      end

      fake_http = fn _ ->
        %{
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "OK"}}],
          "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 10, "total_tokens" => 15}
        }
      end

      tp = "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01"

      assert {:ok, %{"content" => "OK"}, _usage} =
               Elixir.Hugo.Provider.chat_completion(
                 %{messages: [%{"role" => "user", "content" => "Hi"}]},
                 http: fake_http,
                 observe: observe,
                 traceparent: tp,
                 model: "capoeira/qwen4-35b-a3b"
               )

      assert_receive {:observed, event}, 1000
      assert event.name == :model_call
      assert event.status == :ok
      assert event.provider == "capoeira"
      assert event.model == "capoeira/qwen4-35b-a3b"
      assert event.traceparent == tp
      assert event.trace_id == "0123456789abcdef0123456789abcdef"
      assert event.usage.total_tokens == 15

      crashing_observe = fn _ -> raise "sink down" end

      assert {:ok, %{"content" => "OK"}, _usage} =
               Elixir.Hugo.Provider.chat_completion(
                 %{messages: [%{"role" => "user", "content" => "Hi"}]},
                 http: fake_http,
                 observe: crashing_observe,
                 model: "capoeira/qwen4-35b-a3b"
               )
    end

    test "capoeira keyless loopback omits authorization header and propagates trace headers" do
      parent = self()
      tp = "00-fedcba9876543210fedcba9876543210-abcdef0123456789-01"

      reply_body =
        ~s({"choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":2,"completion_tokens":1,"total_tokens":3}})

      Process.put(:hugo_httpc_fun, fn :post, {url, headers, _ct, _body}, options, _opts ->
        send(parent, {:httpc, url, headers, options})
        {:ok, {{~c"HTTP/1.1", 200, ~c"OK"}, [], reply_body}}
      end)

      try do
        assert {:ok, %{"content" => "ok"}, %{total_tokens: 3}} =
                 Elixir.Hugo.Provider.chat_completion(
                   %{messages: [%{"role" => "user", "content" => "ping"}]},
                   model: "capoeira/qwen4-35b-a3b",
                   traceparent: tp,
                   tracestate: "boiuna=v0.3"
                 )

        assert_receive {:httpc, url, headers, options}, 1000
        assert to_string(url) == "http://127.0.0.1:8011/v1/chat/completions"
        refute Keyword.has_key?(options, :ssl)

        refute Enum.any?(headers, fn {k, _v} ->
                 String.downcase(to_string(k)) == "authorization"
               end)

        assert {~c"traceparent", String.to_charlist(tp)} in headers
        assert {~c"tracestate", ~c"boiuna=v0.3"} in headers
      after
        Process.delete(:hugo_httpc_fun)
      end
    end

    test "capoeira propagates TRACEPARENT from env and generates one when absent" do
      parent = self()
      env_tp = "00-11111111111111112222222222222222-3333333333333333-01"
      reply_body = ~s({"choices":[{"message":{"role":"assistant","content":"ok"}}]})
      saved = System.get_env("TRACEPARENT")

      Process.put(:hugo_httpc_fun, fn :post, {_url, headers, _ct, _body}, _options, _opts ->
        send(parent, {:headers, headers})
        {:ok, {{~c"HTTP/1.1", 200, ~c"OK"}, [], reply_body}}
      end)

      try do
        System.put_env("TRACEPARENT", env_tp)

        assert {:ok, _msg, _usage} =
                 Elixir.Hugo.Provider.chat_completion(
                   %{messages: [%{"role" => "user", "content" => "ping"}]},
                   model: "capoeira/qwen4-35b-a3b"
                 )

        assert_receive {:headers, h1}, 1000
        assert {~c"traceparent", String.to_charlist(env_tp)} in h1

        System.delete_env("TRACEPARENT")

        assert {:ok, _msg, _usage} =
                 Elixir.Hugo.Provider.chat_completion(
                   %{messages: [%{"role" => "user", "content" => "ping"}]},
                   model: "capoeira/qwen4-35b-a3b"
                 )

        assert_receive {:headers, h2}, 1000
        {_, generated_tp} = List.keyfind(h2, ~c"traceparent", 0)
        assert {:ok, _parsed} = Hugo.Trace.parse_traceparent(to_string(generated_tp))
      after
        Process.delete(:hugo_httpc_fun)
        if saved, do: System.put_env("TRACEPARENT", saved), else: System.delete_env("TRACEPARENT")
      end
    end

    test "non-loopback capoeira URL fails closed without invoking http seam" do
      saved = System.get_env("HUGO_CAPOEIRA_BASE_URL")
      System.put_env("HUGO_CAPOEIRA_BASE_URL", "http://example.com/v1")

      fake_http = fn _ ->
        send(self(), :should_not_run)
        %{}
      end

      try do
        assert {:error, reason} =
                 Elixir.Hugo.Provider.chat_completion(
                   %{messages: [%{"role" => "user", "content" => "Hi"}]},
                   http: fake_http,
                   model: "capoeira/qwen4-35b-a3b"
                 )

        assert reason =~ "127.0.0.1 or localhost"
        refute_receive :should_not_run, 200
      after
        if saved,
          do: System.put_env("HUGO_CAPOEIRA_BASE_URL", saved),
          else: System.delete_env("HUGO_CAPOEIRA_BASE_URL")
      end
    end

    test "chat_completion structures event with allowlisted attributes via 2-arity http seam" do
      parent = self()

      fake_http = fn body, meta ->
        send(parent, {:call, body, meta})

        %{
          "choices" => [
            %{"message" => %{"role" => "assistant", "content" => "OK", "tool_calls" => []}}
          ],
          "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 10, "total_tokens" => 15}
        }
      end

      tp = "00-aaaaaaaaaaaaaaaabbbbbbbbbbbbbbbb-cccccccccccccccc-01"

      assert {:ok, %{"content" => "OK"}, %{total_tokens: 15}} =
               Elixir.Hugo.Provider.chat_completion(
                 %{messages: [%{"role" => "user", "content" => "Hi"}]},
                 http: fake_http,
                 traceparent: tp,
                 model: "capoeira/qwen4-35b-a3b"
               )

      assert_receive {:call, body, meta}, 1000
      assert body["model"] == "qwen4-35b-a3b"
      assert meta.traceparent == tp
      assert meta.provider == "capoeira"
      assert meta.base_url == "http://127.0.0.1:8011/v1"
    end
  end
end
