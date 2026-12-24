defmodule CodexPooler.Gateway.OpenAICompatibility.ChatCompletionsTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Gateway.OpenAICompatibility.{Chat, ChatCompletions}

  test "projects documented Responses token details in JSON and included stream usage" do
    prompt_details = %{"audio_tokens" => 0, "cache_write_tokens" => 1, "cached_tokens" => 4, "image_tokens" => 2, "text_tokens" => 3}
    completion_details = %{"accepted_prediction_tokens" => 0, "audio_tokens" => 1, "reasoning_tokens" => 2, "rejected_prediction_tokens" => 3, "text_tokens" => 4}

    usage = %{
      "input_tokens_details" => Map.put(prompt_details, "unknown_tokens", 99),
      "output_tokens_details" => Map.put(completion_details, "unknown_tokens", 99)
    }

    for status <- ["completed", "incomplete"] do
      assert_usage_projection(usage, %{"prompt_tokens_details" => prompt_details, "completion_tokens_details" => completion_details}, status)
    end
  end

  test "prefers Chat detail maps including empty maps over Responses details" do
    for details <- [%{}, %{"cached_tokens" => 0, "reasoning_tokens" => 0, "unknown_tokens" => 99}] do
      assert_usage_projection(
        %{
          "prompt_tokens_details" => details,
          "completion_tokens_details" => details,
          "input_tokens_details" => %{"cached_tokens" => 4, "cache_write_tokens" => 1},
          "output_tokens_details" => %{"reasoning_tokens" => 2}
        },
        %{"prompt_tokens_details" => Map.take(details, ["cached_tokens"]), "completion_tokens_details" => Map.take(details, ["reasoning_tokens"])}
      )
    end
  end

  test "omits absent or malformed detail objects and falls back from malformed Chat details" do
    assert_usage_projection(%{}, %{})

    for details <- [nil, false, 1, "invalid", []] do
      assert_usage_projection(%{"input_tokens_details" => details, "output_tokens_details" => details}, %{})
      assert_usage_projection(%{"prompt_tokens_details" => details, "completion_tokens_details" => details}, %{})

      assert_usage_projection(
        %{"prompt_tokens_details" => details, "completion_tokens_details" => details, "input_tokens_details" => %{"cached_tokens" => 0}, "output_tokens_details" => %{"reasoning_tokens" => 0}},
        %{"prompt_tokens_details" => %{"cached_tokens" => 0}, "completion_tokens_details" => %{"reasoning_tokens" => 0}}
      )
    end
  end

  test "omits malformed token detail counters without inventing values" do
    for value <- [nil, -1, 1.5, "1", true, %{}, []] do
      assert_usage_projection(
        %{"input_tokens_details" => %{"cached_tokens" => value, "cache_write_tokens" => 0}, "output_tokens_details" => %{"reasoning_tokens" => value}},
        %{"prompt_tokens_details" => %{"cache_write_tokens" => 0}, "completion_tokens_details" => %{}}
      )
    end
  end

  for value <- [:absent, nil, 0, 7, -1, 1.5, "7", true, false, %{}, []] do
    @compute_units value
    test "projects compute_units #{inspect(value)} in JSON and included stream usage" do
      tokens = %{"input_tokens" => 2, "output_tokens" => 3}
      expected = %{"prompt_tokens" => 2, "completion_tokens" => 3, "total_tokens" => 5}

      usage =
        if @compute_units == :absent,
          do: tokens,
          else: Map.put(tokens, "compute_units", @compute_units)

      expected =
        if @compute_units in [nil, 0, 7],
          do: Map.put(expected, "compute_units", @compute_units),
          else: expected

      response = %{"status" => "completed", "usage" => usage}
      payload = %{"model" => "gpt-example"}
      assert ChatCompletions.normalize_response(response, payload)["usage"] == expected

      terminal =
        sse_event("response.completed", %{"response" => response})
        |> IO.iodata_to_binary()

      for include_usage? <- [true, false] do
        state =
          payload
          |> Map.put("stream_options", %{"include_usage" => include_usage?})
          |> ChatCompletions.stream_state()

        {output, _state} = ChatCompletions.normalize_stream_data(terminal, state)
        chunks = normalized_sse_payloads(output)
        usage_chunks = Enum.filter(chunks, &Map.has_key?(&1, "usage"))

        if include_usage? do
          assert [%{"choices" => [], "usage" => ^expected}] = usage_chunks
        else
          assert usage_chunks == []
        end
      end
    end
  end

  test "flat custom declarations return raw input through function arguments" do
    payload = %{
      "model" => "gpt-example",
      "tools" => [%{"type" => "custom", "name" => "fixture_patch"}]
    }

    item = %{
      "type" => "custom_tool_call",
      "name" => "fixture_patch",
      "call_id" => "call_fixture",
      "input" => "synthetic patch"
    }

    response =
      ChatCompletions.normalize_response(%{"status" => "completed", "output" => [item]}, payload)

    assert [
             %{
               "type" => "function",
               "function" => %{"name" => "fixture_patch", "arguments" => "synthetic patch"}
             }
           ] = get_in(response, ["choices", Access.at(0), "message", "tool_calls"])

    events = [
      sse_event("response.output_item.added", %{
        "output_index" => 1,
        "item" => Map.put(item, "input", "")
      }),
      sse_event("response.custom_tool_call_input.delta", %{
        "output_index" => 1,
        "delta" => "synthetic patch"
      })
    ]

    {stream, _} =
      ChatCompletions.normalize_stream_data(
        IO.iodata_to_binary(events),
        ChatCompletions.stream_state(payload)
      )

    calls =
      normalized_sse_payloads(stream)
      |> Enum.flat_map(&(get_in(&1, ["choices", Access.at(0), "delta", "tool_calls"]) || []))

    assert [
             %{
               "index" => 0,
               "type" => "function",
               "function" => %{"name" => "fixture_patch", "arguments" => ""}
             },
             %{"index" => 0, "function" => %{"arguments" => "synthetic patch"}}
           ] = calls
  end

  test "completed function and custom calls request tool execution in JSON and SSE" do
    for type <- ["function_call", "custom_tool_call"],
        {status, expected} <- [
          {"completed", "tool_calls"},
          {"incomplete", "length"},
          {"failed", "stop"}
        ] do
      response = %{
        "id" => "resp_fixture_tools",
        "status" => status,
        "output" => [
          %{
            "type" => type,
            "call_id" => "call_fixture",
            "name" => "fixture_value",
            "arguments" => "{}",
            "input" => "synthetic input"
          }
        ]
      }

      normalized = ChatCompletions.normalize_response(response, %{"model" => "gpt-example"})
      assert get_in(normalized, ["choices", Access.at(0), "finish_reason"]) == expected

      if status == "completed" do
        event =
          sse_event("response.completed", %{
            "type" => "response.completed",
            "response" => response
          })

        {stream, state} =
          ChatCompletions.normalize_stream_data(
            IO.iodata_to_binary(event),
            ChatCompletions.stream_state(%{"model" => "gpt-example"})
          )

        assert state.terminal_seen?

        assert Enum.any?(
                 normalized_sse_payloads(stream),
                 &(get_in(&1, ["choices", Access.at(0), "finish_reason"]) == "tool_calls")
               )
      end
    end
  end

  describe "normalize_response/2" do
    test "reads only output_text parts of messages in their original order" do
      output = [
        %{"type" => "provider_extension", "content" => [%{"type" => "output_text", "text" => "synthetic item marker"}]},
        %{
          "type" => "message",
          "content" => [
            %{"type" => "output_text", "text" => "first"},
            %{"type" => "provider_extension", "text" => "synthetic part marker"},
            %{"type" => "output_text", "text" => " second"}
          ]
        }
      ]

      response = ChatCompletions.normalize_response(%{"status" => "completed", "output" => output}, %{"model" => "sample-model"})
      assert [%{"message" => %{"content" => "first second"}}] = response["choices"]
    end

    test "preserves a literal provider service tier and omits absent or non-string tiers" do
      payload = %{"model" => "gpt-example"}

      assert ChatCompletions.normalize_response(
               %{"id" => "resp_fast", "status" => "completed", "service_tier" => "fast"},
               payload
             )["service_tier"] == "fast"

      for response <- [
            %{"id" => "resp_absent", "status" => "completed"},
            %{"id" => "resp_non_string", "status" => "completed", "service_tier" => 1}
          ] do
        refute Map.has_key?(ChatCompletions.normalize_response(response, payload), "service_tier")
      end
    end

    test "projects completed custom tool calls without parsing free-form input" do
      input = "print(\"hello\")\nreturn 42"

      normalized =
        ChatCompletions.normalize_response(
          %{
            "id" => "resp_custom_fixture",
            "status" => "completed",
            "output" => [
              %{
                "type" => "custom_tool_call",
                "call_id" => "call_custom_fixture",
                "name" => "code_exec",
                "input" => input
              }
            ]
          },
          %{"model" => "gpt-example"}
        )

      assert get_in(normalized, ["choices", Access.at(0), "message", "tool_calls"]) == [
               %{
                 "id" => "call_custom_fixture",
                 "type" => "custom",
                 "custom" => %{"name" => "code_exec", "input" => input},
                 "index" => 0
               }
             ]
    end
  end

  describe "normalize_stream_data/2" do
    test "tool indexes exclude reasoning and message output items" do
      events = [
        sse_event("response.output_item.added", %{
          "item" => %{"type" => "reasoning"},
          "output_index" => 0
        }),
        sse_event("response.output_item.added", %{
          "item" => %{
            "type" => "custom_tool_call",
            "call_id" => "call_patch",
            "name" => "fixture_patch"
          },
          "output_index" => 1
        }),
        sse_event("response.custom_tool_call_input.delta", %{
          "output_index" => 1,
          "delta" => "synthetic patch"
        }),
        sse_event("response.output_item.added", %{
          "item" => %{
            "type" => "function_call",
            "call_id" => "call_read",
            "name" => "fixture_read",
            "arguments" => ""
          },
          "output_index" => 3
        }),
        sse_event("response.function_call_arguments.delta", %{
          "output_index" => 3,
          "delta" => "{}"
        })
      ]

      {stream, _state} =
        ChatCompletions.normalize_stream_data(
          IO.iodata_to_binary(events),
          ChatCompletions.stream_state(%{"model" => "gpt-example"})
        )

      calls =
        normalized_sse_payloads(stream)
        |> Enum.flat_map(&(get_in(&1, ["choices", Access.at(0), "delta", "tool_calls"]) || []))

      assert Enum.map(calls, & &1["index"]) == [0, 0, 1, 1]
    end

    test "normalizes a terminal event framed by standalone CR before stream close" do
      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

      terminal =
        "event: response.completed\r" <>
          "data: " <>
          CodexPooler.JSON.encode!(%{
            "type" => "response.completed",
            "response" => %{"id" => "resp_chat_cr", "status" => "completed", "output" => []}
          }) <>
          "\r\r"

      assert {output, state} = ChatCompletions.normalize_stream_data(terminal, state)
      assert state.terminal_seen?
      assert output =~ "\"finish_reason\":\"stop\""

      assert {"", state} = ChatCompletions.normalize_stream_data("\n", state)
      assert state.terminal_seen?
    end

    test "carries split stream parser state explicitly" do
      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

      split_event =
        [
          "event: response.output_text.delta\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.output_text.delta",
            "delta" => "split answer"
          })
        ]
        |> IO.iodata_to_binary()

      assert {"", state} = ChatCompletions.normalize_stream_data(split_event, state)
      assert {chunk, _state} = ChatCompletions.normalize_stream_data("\n\n", state)

      assert chunk =~ "\"object\":\"chat.completion.chunk\""
      assert chunk =~ "\"role\":\"assistant\""
      assert chunk =~ "\"content\":\"split answer\""
      refute Process.get({:openai_chat_completions_stream_state, "gpt-example"})
    end

    test "normalizes response.created blocks split across chunk boundaries" do
      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

      event =
        [
          "event: response.created\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.created",
            "response" => %{
              "id" => "resp_split_created",
              "model" => "gpt-example",
              "tools" => [
                %{
                  "type" => "function",
                  "name" => "synthetic_tool",
                  "description" => String.duplicate("synthetic description ", 5_000)
                }
              ]
            }
          })
        ]
        |> IO.iodata_to_binary()

      split_at = div(byte_size(event), 2)
      first = binary_part(event, 0, split_at)
      second = binary_part(event, split_at, byte_size(event) - split_at)

      assert {"", state} = ChatCompletions.normalize_stream_data(first, state)

      assert {chunk, state} = ChatCompletions.normalize_stream_data(second <> "\n\n", state)

      assert chunk =~ "\"object\":\"chat.completion.chunk\""
      assert chunk =~ "\"role\":\"assistant\""
      refute chunk =~ "response.created"
      refute state.discarding_oversized?
    end

    test "discards pathological incomplete response.created blocks without raw passthrough" do
      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

      oversized =
        [
          "event: response.created\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.created",
            "response" => %{
              "id" => "resp_pathological_created",
              "model" => "gpt-example",
              "tools" => [
                %{
                  "type" => "function",
                  "name" => "synthetic_tool",
                  "description" => String.duplicate("synthetic description ", 400_000)
                }
              ]
            }
          })
        ]
        |> IO.iodata_to_binary()

      assert {role_chunk, state} = ChatCompletions.normalize_stream_data(oversized, state)

      assert role_chunk =~ "\"object\":\"chat.completion.chunk\""
      assert role_chunk =~ "\"role\":\"assistant\""
      refute role_chunk =~ "response.created"
      refute role_chunk =~ "synthetic description"
      assert state.discarding_oversized?

      delta =
        [
          "event: response.output_text.delta\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.output_text.delta",
            "delta" => "after overflow"
          }),
          "\n\n"
        ]
        |> IO.iodata_to_binary()

      assert {delta_chunk, state} = ChatCompletions.normalize_stream_data("\n\n" <> delta, state)

      assert delta_chunk =~ "\"content\":\"after overflow\""
      refute delta_chunk =~ "response.output_text.delta"
      refute state.discarding_oversized?
    end

    test "finishes a stream whose terminal exceeds 1 MiB across many chunks" do
      terminal = sse_block("response.completed", %{"response" => %{"id" => "resp_large_terminal", "status" => "completed", "instructions" => String.duplicate("i", 1_100_000), "output" => []}}, "\n")
      stream = sse_block("response.output_text.delta", %{"delta" => "answer"}, "\n") <> terminal
      chunks = for offset <- 0..(byte_size(stream) - 1)//16_384, do: binary_part(stream, offset, min(16_384, byte_size(stream) - offset))
      output = normalize_chunks(chunks)

      assert output =~ "\"content\":\"answer\""
      assert output =~ "\"finish_reason\":\"stop\""
      assert String.ends_with?(output, "data: [DONE]\n\n")
    end

    # Matching on the growing buffer makes the runtime copy all of it for the
    # next chunk; left alone, the buffer is reallocated only as it doubles.
    test "buffers a large event without copying what it already holds on every chunk" do
      for label <- ["event: response.completed\n", ""] do
        head = label <> ~s(data: {"type":"response.completed","response":{"instructions":")
        chunks = [head | List.duplicate(String.duplicate("i", 16_384), 128)]

        {allocations, state} =
          Enum.map_reduce(chunks, ChatCompletions.stream_state(%{"model" => "gpt-example"}), fn chunk, state ->
            {"", state} = ChatCompletions.normalize_stream_data(chunk, state)
            {:binary.referenced_byte_size(state.buffer), state}
          end)

        assert byte_size(state.buffer) == IO.iodata_length(chunks)
        assert allocations |> Enum.uniq() |> length() <= 16
      end
    end

    test "keeps the event after an oversized block whose blank line spans two chunks" do
      for line_ending <- ["\n", "\r\n", "\r"], overflow_at <- [:before_separator, :inside_separator] do
        oversized = sse_block("response.output_text.done", %{"text" => String.duplicate("a", 8_400_000)}, line_ending)
        body = binary_part(oversized, 0, byte_size(oversized) - 2 * byte_size(line_ending))
        next = line_ending <> sse_block("response.output_text.delta", %{"delta" => "after overflow"}, line_ending)
        chunks = if overflow_at == :before_separator, do: [body, line_ending, next], else: [body <> line_ending, next]

        assert normalize_chunks(chunks) =~ "\"content\":\"after overflow\"", "lost the next event for #{inspect(line_ending)} #{overflow_at}"
      end
    end

    test "emits function-call arguments only when the item is added" do
      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})
      arguments = ~s({"timezone":"UTC"})

      item = %{
        "type" => "function_call",
        "id" => "call_terminal_only",
        "name" => "lookup_time",
        "arguments" => arguments
      }

      stream =
        [
          sse_event("response.output_item.added", %{
            "type" => "response.output_item.added",
            "output_index" => 0,
            "item" => item
          }),
          sse_event("response.output_item.done", %{
            "type" => "response.output_item.done",
            "output_index" => 0,
            "item" => item
          })
        ]
        |> IO.iodata_to_binary()

      assert {normalized, _state} = ChatCompletions.normalize_stream_data(stream, state)

      tool_calls =
        normalized
        |> normalized_sse_payloads()
        |> Enum.flat_map(&(get_in(&1, ["choices", Access.at(0), "delta", "tool_calls"]) || []))

      assert Enum.map(tool_calls, &get_in(&1, ["function", "arguments"])) == [arguments]
      assert Enum.map(tool_calls, & &1["id"]) == ["call_terminal_only"]
    end

    test "streams custom tool headers and free-form input fragments" do
      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

      stream =
        [
          sse_event("response.output_item.added", %{
            "type" => "response.output_item.added",
            "output_index" => 0,
            "item" => %{
              "type" => "custom_tool_call",
              "call_id" => "call_custom_fixture",
              "name" => "code_exec",
              "input" => ""
            }
          }),
          sse_event("response.custom_tool_call_input.delta", %{
            "type" => "response.custom_tool_call_input.delta",
            "output_index" => 0,
            "call_id" => "call_custom_fixture",
            "delta" => "print(\"hel"
          }),
          sse_event("response.custom_tool_call_input.delta", %{
            "type" => "response.custom_tool_call_input.delta",
            "output_index" => 0,
            "call_id" => "call_custom_fixture",
            "delta" => "lo\")\nreturn 42"
          })
        ]
        |> IO.iodata_to_binary()

      assert {normalized, _state} = ChatCompletions.normalize_stream_data(stream, state)

      assert normalized
             |> normalized_sse_payloads()
             |> Enum.flat_map(&(get_in(&1, ["choices", Access.at(0), "delta", "tool_calls"]) || [])) ==
               [
                 %{
                   "index" => 0,
                   "id" => "call_custom_fixture",
                   "type" => "custom",
                   "custom" => %{"name" => "code_exec", "input" => ""}
                 },
                 %{"index" => 0, "custom" => %{"input" => "print(\"hel"}},
                 %{"index" => 0, "custom" => %{"input" => "lo\")\nreturn 42"}}
               ]
    end

    test "emits terminal usage from the retained Chat fallback stream options" do
      assert {:ok, %{chat_payload: chat_payload}} =
               Chat.coerce(%{
                 "model" => "gpt-example",
                 "input" => "synthetic fallback stream input",
                 "stream" => true,
                 "stream_options" => %{"include_usage" => true}
               })

      state = ChatCompletions.stream_state(chat_payload)

      terminal =
        sse_event("response.completed", %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_fallback_usage",
            "status" => "completed",
            "usage" => %{"input_tokens" => 2, "output_tokens" => 3, "total_tokens" => 5}
          }
        })
        |> IO.iodata_to_binary()

      assert {output, _state} = ChatCompletions.normalize_stream_data(terminal, state)

      assert Enum.any?(normalized_sse_payloads(output), fn payload ->
               payload["choices"] == [] and
                 payload["usage"] == %{
                   "prompt_tokens" => 2,
                   "completion_tokens" => 3,
                   "total_tokens" => 5
                 }
             end)
    end

    test "adds a literal tier only to chunks emitted after it is observed" do
      state =
        ChatCompletions.stream_state(%{
          "model" => "gpt-example",
          "stream_options" => %{"include_usage" => true}
        })

      early =
        sse_event("response.output_text.delta", %{
          "type" => "response.output_text.delta",
          "delta" => "before tier"
        })
        |> IO.iodata_to_binary()

      assert {early_output, state} = ChatCompletions.normalize_stream_data(early, state)
      refute Enum.any?(normalized_sse_payloads(early_output), &Map.has_key?(&1, "service_tier"))

      terminal =
        sse_event("response.completed", %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_late_tier",
            "status" => "completed",
            "service_tier" => "fast",
            "usage" => %{"input_tokens" => 2, "output_tokens" => 3, "total_tokens" => 5}
          }
        })
        |> IO.iodata_to_binary()

      assert {terminal_output, _state} = ChatCompletions.normalize_stream_data(terminal, state)

      assert Enum.all?(normalized_sse_payloads(terminal_output), fn payload ->
               payload["service_tier"] == "fast"
             end)
    end

    test "omits absent and non-string observed stream tiers" do
      for tier <- [nil, 1] do
        state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

        stream =
          sse_event("response.created", %{
            "type" => "response.created",
            "response" => %{"id" => "resp_tier_omitted", "service_tier" => tier}
          })
          |> IO.iodata_to_binary()

        assert {output, _state} = ChatCompletions.normalize_stream_data(stream, state)
        refute Enum.any?(normalized_sse_payloads(output), &Map.has_key?(&1, "service_tier"))
      end
    end

    for type <- ["response.failed", "error"], prefix <- [:none, :created, :text, :tool] do
      test "#{type} emits one sanitized error after #{prefix}, without a successful finish" do
        assert_failed_stream_terminal(unquote(type), unquote(prefix))
      end
    end

    test "blank event labels use the data type while nonblank mismatches remain rejected" do
      failed = %{
        "type" => "response.failed",
        "prompt" => "private-chat-prompt-sentinel",
        "response" => %{
          "id" => "resp_chat_blank",
          "status" => "failed",
          "error" => %{"code" => "server_error", "message" => "provider detail"}
        }
      }

      for event_line <- ["", "event:\n", "event: \t \n"] do
        state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

        stream =
          IO.iodata_to_binary([
            event_line,
            "data: ",
            CodexPooler.JSON.encode!(failed),
            "\n\n",
            sse_event("response.completed", %{
              "type" => "response.completed",
              "response" => %{"id" => "resp_chat_late", "status" => "completed"}
            })
          ])

        assert {output, state} = ChatCompletions.normalize_stream_data(stream, state)
        assert [%{"error" => error}] = normalized_sse_payloads(output)
        assert error["message"] == "upstream request failed"
        refute output =~ "private-chat-prompt-sentinel"
        assert state.terminal_seen?
      end

      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})
      mismatch = "event: response.completed\ndata: " <> CodexPooler.JSON.encode!(failed) <> "\n\n"
      assert {"", state} = ChatCompletions.normalize_stream_data(mismatch, state)
      refute state.terminal_seen?
    end

    test "clears only a buffer whose current batch contains a terminal" do
      terminal =
        sse_event("response.completed", %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_current_batch", "status" => "completed"}
        })
        |> IO.iodata_to_binary()

      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})
      assert {_output, terminal_state} = ChatCompletions.normalize_stream_data(terminal, state)
      assert terminal_state.terminal_seen?
      assert terminal_state.buffer == ""

      assert {"", later_state} =
               ChatCompletions.normalize_stream_data("data: partial", terminal_state)

      assert later_state.terminal_seen?
      assert later_state.buffer == "data: partial"

      assert {"", repeated_terminal_state} =
               ChatCompletions.normalize_stream_data(
                 terminal <> "data: partial",
                 terminal_state
               )

      assert repeated_terminal_state.terminal_seen?
      assert repeated_terminal_state.buffer == ""

      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})

      assert {_output, same_batch_state} =
               ChatCompletions.normalize_stream_data(terminal <> "data: partial", state)

      assert same_batch_state.terminal_seen?
      assert same_batch_state.buffer == ""
    end
  end

  describe "synthetic_terminal_failure_chunk/2" do
    test "emits the nested chat error payload and latches the terminal" do
      state = ChatCompletions.stream_state(%{"model" => "gpt-example"})
      message = "synthetic public stream failure"

      assert {chunk, state} =
               ChatCompletions.synthetic_terminal_failure_chunk(state, message)

      assert state.terminal_seen?

      assert normalized_sse_payloads(chunk) == [
               %{
                 "error" => %{
                   "message" => message,
                   "type" => "server_error",
                   "code" => "server_error",
                   "param" => nil
                 }
               }
             ]

      refute chunk =~ "data: [DONE]"
      refute chunk =~ "finish_reason"
    end
  end

  defp assert_failed_stream_terminal(type, prefix) do
    state = ChatCompletions.stream_state(%{"model" => "gpt-example", "stream_options" => %{"include_usage" => true}})
    prefix_events = failed_stream_prefix(prefix)
    {prefix_output, state} = ChatCompletions.normalize_stream_data(IO.iodata_to_binary(prefix_events), state)
    assert prefix_output != "" == (prefix != :none)

    error = %{"code" => "server_error", "message" => "synthetic provider detail", "param" => "synthetic_param"}
    failed = if type == "error", do: %{"type" => type, "error" => error}, else: %{"type" => type, "response" => %{"status" => "failed", "error" => error}}
    terminal = sse_event(type, failed) |> IO.iodata_to_binary()
    {output, state} = ChatCompletions.normalize_stream_data(terminal, state)

    assert [%{"error" => public_error}] = normalized_sse_payloads(output)
    assert public_error == %{"type" => "server_error", "code" => "server_error", "message" => "upstream request failed"}
    assert state.terminal_seen?
    refute output =~ "finish_reason"
    refute output =~ "data: [DONE]"
    refute output =~ "synthetic provider detail"
    refute output =~ "synthetic_param"
    completed = sse_event("response.completed", %{"type" => "response.completed", "response" => %{"status" => "completed"}})
    assert {"", _state} = ChatCompletions.normalize_stream_data(IO.iodata_to_binary([terminal, completed]), state)
  end

  defp failed_stream_prefix(:none), do: []
  defp failed_stream_prefix(:created), do: sse_event("response.created", %{"type" => "response.created", "response" => %{"status" => "in_progress"}})
  defp failed_stream_prefix(:text), do: sse_event("response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "synthetic text"})
  defp failed_stream_prefix(:tool), do: sse_event("response.output_item.added", %{"type" => "response.output_item.added", "output_index" => 0, "item" => %{"type" => "function_call", "id" => "fc_synthetic", "call_id" => "call_synthetic", "name" => "synthetic_tool", "arguments" => ""}})

  defp assert_usage_projection(details, expected_details, status \\ "completed") do
    usage = Map.merge(%{"input_tokens" => 5, "output_tokens" => 3, "compute_units" => 7}, details)
    expected = Map.merge(%{"prompt_tokens" => 5, "completion_tokens" => 3, "total_tokens" => 8, "compute_units" => 7}, expected_details)
    response = %{"status" => status, "usage" => usage}
    payload = %{"model" => "gpt-example", "stream_options" => %{"include_usage" => true}}
    assert ChatCompletions.normalize_response(response, payload)["usage"] == expected
    terminal = sse_event("response.#{status}", %{"type" => "response.#{status}", "response" => response}) |> IO.iodata_to_binary()
    {stream, state} = ChatCompletions.normalize_stream_data(terminal, ChatCompletions.stream_state(payload))
    assert state.terminal_seen?
    assert [%{"choices" => [], "usage" => ^expected}] = Enum.filter(normalized_sse_payloads(stream), &Map.has_key?(&1, "usage"))
    assert String.ends_with?(stream, "data: [DONE]\n\n")
  end

  defp sse_event(type, data),
    do: ["event: ", type, "\n", "data: ", CodexPooler.JSON.encode!(data), "\n\n"]

  defp normalized_sse_payloads(normalized) do
    normalized
    |> String.split("\n\n", trim: true)
    |> Enum.map(&String.replace_prefix(&1, "data: ", ""))
    |> Enum.reject(&String.contains?(&1, "[DONE]"))
    |> Enum.map(&CodexPooler.JSON.decode!/1)
  end

  defp sse_block(type, payload, line_ending),
    do: IO.iodata_to_binary(["event: ", type, line_ending, "data: ", CodexPooler.JSON.encode!(Map.put(payload, "type", type)), line_ending, line_ending])

  defp normalize_chunks(chunks) do
    {output, _state} = Enum.map_reduce(chunks, ChatCompletions.stream_state(%{"model" => "gpt-example"}), &ChatCompletions.normalize_stream_data/2)
    IO.iodata_to_binary(output)
  end
end
