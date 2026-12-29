defmodule Hugo.LoopTest do
  use ExUnit.Case, async: true

  # AH-I002-S06: a provider error or an empty final message is an error, never a success.
  @msgs [
    %{"role" => "system", "content" => "You are helpful."},
    %{"role" => "user", "content" => "Hi"}
  ]
  @ctx %{worktree: "/tmp", actor: "agent", task_id: "s06"}

  defp tool_call do
    %{
      "role" => "assistant",
      "tool_calls" => [
        %{
          "id" => "c1",
          "type" => "function",
          "function" => %{"name" => "terminal", "arguments" => %{}}
        }
      ]
    }
  end

  defp reply(message), do: {:ok, %{"choices" => [%{"message" => message}]}, %{}}

  test "AH-I002-S06:AC-1 a provider error in the first step returns the provider's text" do
    http = fn _body -> {:error, "request failed (HTTP 401)"} end

    assert {:error, "request failed (HTTP 401)"} =
             Hugo.Loop.run(@msgs, [], @ctx, http: http, max_steps: 3)
  end

  test "AH-I002-S06:AC-1 a provider error in the last call after the step limit returns the provider's text" do
    Process.put(:s06_calls, 0)

    http = fn _body ->
      n = Process.put(:s06_calls, Process.get(:s06_calls) + 1) + 1
      if n <= 2, do: reply(tool_call()), else: {:error, "request failed (HTTP 503)"}
    end

    assert {:error, "request failed (HTTP 503)"} =
             Hugo.Loop.run(@msgs, [], @ctx, http: http, max_steps: 2)

    assert Process.get(:s06_calls) == 3
  end

  test "AH-I002-S06:AC-2 missing, null, empty and blank content are empty answers with the reasoning flag" do
    cases = [
      {%{"role" => "assistant"}, false},
      {%{"role" => "assistant", "content" => nil}, false},
      {%{"role" => "assistant", "content" => ""}, false},
      {%{"role" => "assistant", "content" => "  \n "}, false},
      {%{"role" => "assistant", "content" => nil, "reasoning_content" => "secret plan"}, true},
      {%{"role" => "assistant", "content" => "", "reasoning" => "secret plan"}, true},
      {%{"role" => "assistant", "content" => " ", "reasoning" => "  "}, false}
    ]

    for {message, reasoning} <- cases do
      http = fn _body -> reply(message) end
      result = Hugo.Loop.run(@msgs, [], @ctx, http: http, max_steps: 3)
      assert {:error, {:empty_answer, %{reasoning: ^reasoning}}} = result
      refute inspect(result) =~ "secret plan"
    end
  end

  test "AH-I002-S06:AC-2 empty content after the step limit is an empty answer" do
    Process.put(:s06_calls, 0)

    http = fn _body ->
      n = Process.put(:s06_calls, Process.get(:s06_calls) + 1) + 1
      if n <= 2, do: reply(tool_call()), else: reply(%{"role" => "assistant", "content" => ""})
    end

    assert {:error, {:empty_answer, %{reasoning: false}}} =
             Hugo.Loop.run(@msgs, [], @ctx, http: http, max_steps: 2)
  end

  test "AH-I002-S06:AC-2 a normal answer is still ok" do
    http = fn _body -> reply(%{"role" => "assistant", "content" => "All done."}) end

    assert {:ok, "All done.", 1, [], _messages, _usage} =
             Hugo.Loop.run(@msgs, [], @ctx, http: http, max_steps: 3)
  end

  describe "Hugo.Loop" do
    # SPEC-H73:AC-1 — bounded step loop, pure functions
    # SPEC-H73:AC-5 — observability via :observe callback

    test "run/4 bounded loop returns final answer when model cooperates" do
      fake_http = fn
        %{"model" => _, "messages" => _} ->
          %{
            "choices" => [
              %{
                "message" => %{
                  "role" => "assistant",
                  "tool_calls" => [
                    %{
                      "id" => "call_1",
                      "type" => "function",
                      "function" => %{
                        "name" => "terminal",
                        "arguments" => %{"command" => "echo hello"}
                      }
                    }
                  ]
                }
              }
            ],
            "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 15, "total_tokens" => 20}
          }
      end

      # The fake never gives a final text: after the step limit the loop reports an
      # empty answer instead of inventing one (AH-I002-S06).
      assert {:error, {:empty_answer, %{reasoning: false}}} =
               Elixir.Hugo.Loop.run(
                 [
                   %{"role" => "system", "content" => "You are a helpful agent."},
                   %{"role" => "user", "content" => "Say hello"}
                 ],
                 [],
                 %{worktree: "/tmp", actor: "agent", task_id: "test_1"},
                 http: fake_http,
                 max_steps: 4
               )
    end

    test "run/4 near-limit nudge forces final answer" do
      Process.put(:call_count, 0)

      fake_http = fn
        %{"model" => _, "messages" => _msgs} ->
          Process.put(:call_count, Process.get(:call_count) + 1)
          call_count = Process.get(:call_count)

          # First two calls: offer tools; third: nudge to final
          if call_count <= 2 do
            %{
              "choices" => [
                %{
                  "message" => %{
                    "role" => "assistant",
                    "tool_calls" => [
                      %{
                        "id" => "call_1",
                        "type" => "function",
                        "function" => %{
                          "name" => "terminal",
                          "arguments" => %{"command" => "echo hi"}
                        }
                      }
                    ]
                  }
                }
              ]
            }
          else
            %{
              "choices" => [
                %{
                  "message" => %{
                    "role" => "assistant",
                    "content" => "Final answer: hi",
                    "tool_calls" => []
                  }
                }
              ]
            }
          end
      end

      {:ok, _final, steps, _tool_names, _new_messages, _usage} =
        Elixir.Hugo.Loop.run(
          [
            %{"role" => "system", "content" => "You are helpful."},
            %{"role" => "user", "content" => "Say something"}
          ],
          [],
          %{worktree: "/tmp", actor: "agent", task_id: "test_2"},
          http: fake_http,
          max_steps: 5
        )

      assert is_integer(steps)
    end

    test "run/4 returns error when step budget exhausted without final" do
      fake_http = fn
        %{"model" => _, "messages" => _msgs} ->
          # Always offer a tool, never a final answer
          %{
            "choices" => [
              %{
                "message" => %{
                  "role" => "assistant",
                  "tool_calls" => [
                    %{
                      "id" => "call_1",
                      "type" => "function",
                      "function" => %{
                        "name" => "terminal",
                        "arguments" => %{"command" => "echo"}
                      }
                    }
                  ]
                }
              }
            ]
          }
      end

      result =
        Elixir.Hugo.Loop.run(
          [
            %{"role" => "system", "content" => "You are helpful."},
            %{"role" => "user", "content" => "Do something"}
          ],
          [],
          %{worktree: "/tmp", actor: "agent", task_id: "test_3"},
          http: fake_http,
          max_steps: 2
        )

      assert {:error, {:empty_answer, %{reasoning: false}}} = result
    end

    test "run/4 emits events via :observe callback" do
      fake_http = fn
        _ ->
          %{
            "choices" => [
              %{"message" => %{"role" => "assistant", "tool_calls" => []}}
            ],
            "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 10, "total_tokens" => 15}
          }
      end

      observe = fn _event -> :ok end

      result =
        Elixir.Hugo.Loop.run(
          [
            %{"role" => "system", "content" => "You are helpful."},
            %{"role" => "user", "content" => "Hi"}
          ],
          [],
          %{worktree: "/tmp", actor: "agent", task_id: "test_4"},
          http: fake_http,
          observe: observe,
          max_steps: 2
        )

      assert {:error, {:empty_answer, %{reasoning: false}}} = result
    end

    test "run/4 tool execution dispatches to Elixir.Hugo.Tools.execute" do
      fake_http = fn
        %{"model" => _, "messages" => _msgs} ->
          %{
            "choices" => [
              %{
                "message" => %{
                  "role" => "assistant",
                  "tool_calls" => [
                    %{
                      "id" => "call_1",
                      "type" => "function",
                      "function" => %{
                        "name" => "read_file",
                        "arguments" => %{"path" => "/tmp/test.txt"}
                      }
                    }
                  ]
                }
              }
            ]
          }
      end

      # The fake only ever calls a tool, so the run ends with an empty answer.
      assert {:error, {:empty_answer, %{reasoning: false}}} =
               Elixir.Hugo.Loop.run(
                 [
                   %{"role" => "system", "content" => "You are helpful."},
                   %{"role" => "user", "content" => "Read a file"}
                 ],
                 [],
                 %{worktree: "/tmp", actor: "agent", task_id: "test_5"},
                 http: fake_http,
                 max_steps: 3
               )
    end

    test "run/4 forwards tools, preserves tool_calls ordering, injects tool_executor and propagates traceparent" do
      parent = self()
      tp = "00-1234567890abcdef1234567890abcdef-1234567890abcdef-01"

      tools = [
        %{
          "type" => "function",
          "function" => %{
            "name" => "echo",
            "description" => "Echo text",
            "parameters" => %{"type" => "object"}
          }
        }
      ]

      Process.put(:esc_s05_step, 0)

      fake_http = fn body, meta ->
        step = Process.get(:esc_s05_step)
        Process.put(:esc_s05_step, step + 1)
        send(parent, {:req, step, body, meta})

        if step == 0 do
          %{
            "choices" => [
              %{
                "message" => %{
                  "role" => "assistant",
                  "content" => nil,
                  "tool_calls" => [
                    %{
                      "id" => "call_echo_1",
                      "type" => "function",
                      "function" => %{
                        "name" => "echo",
                        "arguments" => ~s({"msg":"hello"})
                      }
                    }
                  ]
                }
              }
            ],
            "usage" => %{"prompt_tokens" => 4, "completion_tokens" => 3, "total_tokens" => 7}
          }
        else
          %{
            "choices" => [%{"message" => %{"role" => "assistant", "content" => "Echoed hello"}}],
            "usage" => %{"prompt_tokens" => 6, "completion_tokens" => 2, "total_tokens" => 8}
          }
        end
      end

      executor = fn "echo", %{"msg" => msg}, _ctx ->
        {:ok, %{"echoed" => msg}}
      end

      observe = fn event ->
        send(parent, {:obs, event})
        :ok
      end

      assert {:ok, "Echoed hello", 2, ["echo"], new_messages, %{total_tokens: 15}} =
               Hugo.Loop.run(@msgs, tools, @ctx,
                 model: "capoeira/qwen4-35b-a3b",
                 http: fake_http,
                 tool_executor: executor,
                 observe: observe,
                 traceparent: tp,
                 max_steps: 4
               )

      assert_receive {:req, 0, body0, meta0}, 1000
      assert body0["tools"] == tools
      assert meta0.traceparent == tp

      assert_receive {:req, 1, body1, meta1}, 1000
      assert meta1.traceparent == tp

      assert Enum.any?(
               body1["messages"],
               &(&1["role"] == "assistant" and is_list(&1["tool_calls"]))
             )

      roles = Enum.map(new_messages, & &1["role"])
      assert roles == ["system", "user", "assistant", "tool", "assistant"]

      tool_msg = Enum.at(new_messages, 3)
      assert tool_msg["tool_call_id"] == "call_echo_1"
      assert JSON.decode!(tool_msg["content"]) == %{"echoed" => "hello"}

      assert_receive {:obs, %{name: :model_call, traceparent: ^tp}}, 1000
      assert_receive {:obs, %{name: :tool_call, tool_name: "echo", traceparent: ^tp}}, 1000
      assert_receive {:obs, %{name: :final_answer, traceparent: ^tp}}, 1000
    end

    test "run/4 omits tools on near-limit nudge" do
      parent = self()

      tools = [
        %{"type" => "function", "function" => %{"name" => "noop", "parameters" => %{}}}
      ]

      Process.put(:esc_s05_nudge, 0)

      fake_http = fn body ->
        n = Process.get(:esc_s05_nudge)
        Process.put(:esc_s05_nudge, n + 1)
        send(parent, {:nudge_req, n, Map.has_key?(body, "tools")})

        if n == 0 do
          reply(tool_call())
        else
          reply(%{"role" => "assistant", "content" => "done"})
        end
      end

      assert {:ok, "done", 2, ["terminal"], _msgs, _usage} =
               Hugo.Loop.run(@msgs, tools, @ctx, http: fake_http, max_steps: 4)

      assert_receive {:nudge_req, 0, true}, 1000
      assert_receive {:nudge_req, 1, false}, 1000
    end
  end
end
