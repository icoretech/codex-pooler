defmodule CodexPooler.Gateway.Runtime.Streaming.DownstreamStreamTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Runtime.Streaming.DownstreamStream
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol

  describe "endpoint/2" do
    test "selects the typed upstream endpoint from request options" do
      opts = RequestOptions.build(%{}, "/backend-api/codex/responses", %{})

      assert DownstreamStream.endpoint(%{}, opts) == "/backend-api/codex/responses"
    end
  end

  describe "initial_state/2 and normalize_data/4" do
    test "marks only websocket bridge response sources as committed" do
      opts = public_responses_stream_opts()

      assert %{bridge_committed?: true, target: :relay} =
               DownstreamStream.initial_state(:relay, opts, :websocket_bridge)

      refute Map.has_key?(DownstreamStream.initial_state(:relay, opts, :http), :bridge_committed?)
      refute Map.has_key?(DownstreamStream.initial_state(:relay, opts), :bridge_committed?)
    end

    test "synthesizes a terminal after a hidden bridge commit" do
      opts = public_responses_stream_opts()
      initial_state = DownstreamStream.initial_state(:relay, opts, :websocket_bridge)

      reason = %Finch.TransportError{reason: :closed}

      assert DownstreamStream.terminal_missing_interruption_reason(initial_state, reason) ==
               {:upstream_stream_interrupted, reason}

      assert {failure, state} =
               DownstreamStream.synthetic_terminal_failure(initial_state, :upstream_interrupted)

      assert [%{"event" => "error", "data" => data}] = public_sse_events(failure)
      assert data["type"] == "error"
      assert data["code"] == "server_error"
      assert data["error"]["code"] == "server_error"
      refute Map.has_key?(data, "response")
      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) == reason
    end

    test "emits one unnormalized D1 hybrid error SSE block for a synthetic terminal failure" do
      opts = public_responses_stream_opts()
      initial_state = DownstreamStream.initial_state(:relay, opts, :websocket_bridge)

      assert {failure, _state} =
               DownstreamStream.synthetic_terminal_failure(initial_state, :upstream_interrupted)

      assert [block] = String.split(failure, "\n\n", trim: true)
      assert failure == block <> "\n\n"
      assert ["event: error", "data: " <> data] = String.split(block, "\n")

      assert %{
               "code" => "server_error",
               "error" => nested_error,
               "message" => message,
               "param" => nil,
               "sequence_number" => sequence_number,
               "type" => "error"
             } = payload = CodexPooler.JSON.decode!(data)

      assert Enum.sort(Map.keys(payload)) == [
               "code",
               "error",
               "message",
               "param",
               "sequence_number",
               "type"
             ]

      assert is_integer(sequence_number)

      assert %{
               "code" => "server_error",
               "message" => ^message,
               "param" => nil,
               "type" => "server_error"
             } = nested_error

      assert Enum.sort(Map.keys(nested_error)) == ["code", "message", "param", "type"]
    end

    test "keep public OpenAI chat stream parser state beside the relay target" do
      opts =
        RequestOptions.build(
          %{
            public_openai_chat_stream: true,
            openai_chat_payload: %{"model" => "gpt-example"}
          },
          "/v1/chat/completions",
          %{}
        )

      state = DownstreamStream.initial_state(:websocket, opts)

      assert %{target: :websocket, public_openai_chat: %{buffer: "", model: "gpt-example"}} =
               state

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

      assert {"", state} =
               DownstreamStream.normalize_data(split_event, "/v1/chat/completions", opts, state)

      assert {chunk, _state} =
               DownstreamStream.normalize_data("\n\n", "/v1/chat/completions", opts, state)

      assert chunk =~ "\"object\":\"chat.completion.chunk\""
      assert chunk =~ "\"content\":\"split answer\""
    end

    test "blocks keepalive comments while public OpenAI chat SSE is incomplete" do
      opts =
        RequestOptions.build(
          %{
            public_openai_chat_stream: true,
            openai_chat_payload: %{"model" => "gpt-example"}
          },
          "/v1/chat/completions",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      incomplete =
        [
          "event: response.output_text.delta\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.output_text.delta",
            "delta" => "split answer"
          })
        ]
        |> IO.iodata_to_binary()

      split_at = div(byte_size(incomplete), 2)
      first = binary_part(incomplete, 0, split_at)
      second = binary_part(incomplete, split_at, byte_size(incomplete) - split_at)

      assert {"", state} =
               DownstreamStream.normalize_data(first, "/v1/chat/completions", opts, state)

      refute DownstreamStream.keepalive_allowed?(state)

      assert {chunk, state} =
               DownstreamStream.normalize_data(
                 second <> "\n\n",
                 "/v1/chat/completions",
                 opts,
                 state
               )

      assert chunk =~ "\"object\":\"chat.completion.chunk\""
      assert chunk =~ "\"content\":\"split answer\""
      assert DownstreamStream.keepalive_allowed?(state)
    end

    test "normalizes oversized public OpenAI chat blocks without raw passthrough" do
      opts =
        RequestOptions.build(
          %{
            public_openai_chat_stream: true,
            openai_chat_payload: %{"model" => "gpt-example"}
          },
          "/v1/chat/completions",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      oversized =
        [
          "event: response.output_text.delta\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.output_text.delta",
            "delta" => String.duplicate("synthetic chat delta ", 5_000)
          })
        ]
        |> IO.iodata_to_binary()

      split_at = div(byte_size(oversized), 2)
      first = binary_part(oversized, 0, split_at)
      second = binary_part(oversized, split_at, byte_size(oversized) - split_at)

      assert {"", state} =
               DownstreamStream.normalize_data(first, "/v1/chat/completions", opts, state)

      refute DownstreamStream.keepalive_allowed?(state)

      assert {"", state} =
               DownstreamStream.normalize_data(second, "/v1/chat/completions", opts, state)

      refute DownstreamStream.keepalive_allowed?(state)

      assert {chunk, state} =
               DownstreamStream.normalize_data("\n\n", "/v1/chat/completions", opts, state)

      assert chunk =~ "\"object\":\"chat.completion.chunk\""
      assert chunk =~ "synthetic chat delta"
      refute chunk =~ "response.output_text.delta"
      assert DownstreamStream.keepalive_allowed?(state)
    end

    test "preserves public OpenAI chat tool argument deltas after a parsable JSON prefix" do
      opts =
        RequestOptions.build(
          %{
            public_openai_chat_stream: true,
            openai_chat_payload: %{"model" => "gpt-example"}
          },
          "/v1/chat/completions",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      prefix =
        sse_event("response.output_item.added", %{
          "type" => "response.output_item.added",
          "output_index" => 0,
          "item" => %{
            "type" => "function_call",
            "id" => "fc_prefix",
            "call_id" => "call_prefix",
            "name" => "search",
            "arguments" => ~s({"query":"test"})
          }
        })

      assert {prefix_chunk, state} =
               DownstreamStream.normalize_data(prefix, "/v1/chat/completions", opts, state)

      assert [prefix_delta] = chat_sse_chunks(prefix_chunk)
      assert get_in(prefix_delta, ["choices", Access.at(0), "finish_reason"]) == nil

      assert [prefix_tool_call] =
               get_in(prefix_delta, ["choices", Access.at(0), "delta", "tool_calls"])

      assert prefix_tool_call["id"] == "call_prefix"
      assert prefix_tool_call["function"]["name"] == "search"
      assert prefix_tool_call["function"]["arguments"] == ~s({"query":"test"})

      suffix =
        sse_event("response.function_call_arguments.delta", %{
          "type" => "response.function_call_arguments.delta",
          "output_index" => 0,
          "delta" => ~s(, "limit": 10})
        })

      assert {suffix_chunk, state} =
               DownstreamStream.normalize_data(suffix, "/v1/chat/completions", opts, state)

      assert [suffix_delta] = chat_sse_chunks(suffix_chunk)
      assert get_in(suffix_delta, ["choices", Access.at(0), "finish_reason"]) == nil

      assert [suffix_tool_call] =
               get_in(suffix_delta, ["choices", Access.at(0), "delta", "tool_calls"])

      assert suffix_tool_call["function"]["arguments"] == ~s(, "limit": 10})

      completed =
        sse_event("response.completed", %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_tool_prefix", "status" => "completed"}
        })

      assert {terminal_chunk, _state} =
               DownstreamStream.normalize_data(completed, "/v1/chat/completions", opts, state)

      assert terminal_chunk
             |> chat_sse_chunks()
             |> Enum.any?(&match?(%{"choices" => [%{"finish_reason" => "tool_calls"}]}, &1))
    end

    test "passes through non-SSE JSON bodies on backend codex responses stream relay" do
      opts = RequestOptions.build(%{}, "/backend-api/codex/responses", %{"stream" => true})
      state = DownstreamStream.initial_state(:relay, opts)

      json_body =
        CodexPooler.JSON.encode!(%{"id" => "resp_sparse_metadata", "object" => "response"})

      assert {^json_body, ^state} =
               DownstreamStream.normalize_data(
                 json_body,
                 "/backend-api/codex/responses",
                 opts,
                 state
               )
    end

    test "relays bounded misalignment details only to private native HTTP SSE" do
      details = %{
        "error_type" => "synthetic_error_type",
        "detailed_explanation" => "synthetic detailed explanation",
        "steer" => %{
          "message" => "synthetic steer message",
          "unknown" => "unknown-steer-sibling"
        },
        "unknown" => "unknown-detail-sibling"
      }

      event =
        sse_event("response.failed", %{
          "type" => "response.failed",
          "response" => %{
            "status" => "failed",
            "error" => %{
              "code" => "misalignment_policy_violation",
              "message" => "synthetic policy wording",
              "misalignment" => details
            }
          }
        })

      opts = RequestOptions.build(%{}, "/backend-api/codex/responses", %{"stream" => true})

      for target <- [:relay, :websocket] do
        state = DownstreamStream.initial_state(target, opts)

        assert {chunk, _state} =
                 DownstreamStream.normalize_data(
                   event,
                   "/backend-api/codex/responses",
                   opts,
                   state
                 )

        assert [%{"data" => terminal}] = public_sse_events(chunk)

        if target == :relay do
          assert terminal["response"]["error"]["misalignment"] == %{
                   "error_type" => "synthetic_error_type",
                   "detailed_explanation" => "synthetic detailed explanation",
                   "steer" => %{"message" => "synthetic steer message"}
                 }
        else
          refute Map.has_key?(terminal["response"]["error"], "misalignment")
        end

        refute chunk =~ "unknown-detail-sibling"
        refute chunk =~ "unknown-steer-sibling"
      end
    end

    test "omits all private native SSE details when one known field is malformed" do
      event =
        sse_event("response.failed", %{
          "type" => "response.failed",
          "response" => %{
            "status" => "failed",
            "error" => %{
              "code" => "misalignment_policy_violation",
              "message" => "synthetic policy wording",
              "misalignment" => %{
                "error_type" => "synthetic_error_type",
                "detailed_explanation" => 17,
                "steer" => %{"message" => "synthetic steer message"}
              }
            }
          }
        })

      opts = RequestOptions.build(%{}, "/backend-api/codex/responses", %{"stream" => true})
      state = DownstreamStream.initial_state(:relay, opts)

      assert {chunk, _state} =
               DownstreamStream.normalize_data(
                 event,
                 "/backend-api/codex/responses",
                 opts,
                 state
               )

      assert [%{"data" => terminal}] = public_sse_events(chunk)
      refute Map.has_key?(terminal["response"]["error"], "misalignment")
    end

    test "normalizes standalone-CR backend Responses events on normal and compact endpoints" do
      payload = %{
        "type" => "response.completed",
        "response" => %{"id" => "resp_backend_cr", "status" => "completed"}
      }

      source = "event: response.completed\rdata: " <> CodexPooler.JSON.encode!(payload) <> "\r\r"

      for endpoint <- [
            "/backend-api/codex/responses",
            "/backend-api/codex/responses/compact"
          ] do
        opts = RequestOptions.build(%{}, endpoint, %{"stream" => true})
        state = DownstreamStream.initial_state(:relay, opts)

        assert {normalized, state} =
                 DownstreamStream.normalize_data(source, endpoint, opts, state)

        assert normalized ==
                 "event: response.completed\ndata: " <>
                   CodexPooler.JSON.encode!(payload) <> "\n\n"

        assert state.codex_responses_sse_block_state.skip_leading_lf?

        assert {"", state} = DownstreamStream.normalize_data("\n", endpoint, opts, state)
        assert %{buffer: "", carry: "", skip_leading_lf?: false, discarding?: false, overflow_count: 0, last_limit_bytes: nil} = state.codex_responses_sse_block_state
        assert DownstreamStream.terminal_outcome(state) == :completed
      end
    end

    test "passes through oversized incomplete backend codex SSE prefixes without retaining them" do
      attach_stream_buffer_telemetry()
      opts = RequestOptions.build(%{}, "/backend-api/codex/responses", %{"stream" => true})
      state = DownstreamStream.initial_state(:relay, opts)
      oversized = String.duplicate("data: unavailable-upstream-prefix", 260_000)

      assert {^oversized, state} =
               DownstreamStream.normalize_data(
                 oversized,
                 "/backend-api/codex/responses",
                 opts,
                 state
               )

      assert %{buffer: "", carry: "", discarding?: true, overflow_count: 1, last_limit_bytes: 8_388_608} = state.codex_responses_sse_block_state
      assert DownstreamStream.terminal_outcome(state) == nil
      assert {"suffix\n\n", state} = DownstreamStream.normalize_data("suffix\n\n", "/backend-api/codex/responses", opts, state)
      assert %{buffer: "", carry: "", discarding?: false, overflow_count: 1, last_limit_bytes: 8_388_608} = state.codex_responses_sse_block_state
      assert DownstreamStream.terminal_outcome(state) == nil

      assert_receive {[:codex_pooler, :gateway, :stream_buffer, :oversized], %{bytes: bytes, count: 1, max_bytes: 8_388_608},
                      %{
                        buffer: "codex_responses_sse",
                        endpoint: "/backend-api/codex/responses",
                        route_class: route_class
                      }}

      assert bytes > 8_388_608
      assert is_binary(route_class)
    end

    test "blocks keepalive comments while public OpenAI Responses SSE is incomplete" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      incomplete =
        [
          "event: response.created\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.created",
            "response" => %{
              "id" => "resp_public_incomplete_keepalive",
              "tools" => [
                %{
                  "type" => "function",
                  "name" => "synthetic_tool",
                  "description" => String.duplicate("synthetic description ", 4_000)
                }
              ]
            }
          })
        ]
        |> IO.iodata_to_binary()

      split_at = div(byte_size(incomplete), 2)
      first = binary_part(incomplete, 0, split_at)
      second = binary_part(incomplete, split_at, byte_size(incomplete) - split_at)

      assert {"", state} = DownstreamStream.normalize_data(first, "/v1/responses", opts, state)
      refute DownstreamStream.keepalive_allowed?(state)

      assert {_chunk, state} =
               DownstreamStream.normalize_data(second <> "\n\n", "/v1/responses", opts, state)

      assert DownstreamStream.keepalive_allowed?(state)
    end

    test "latches oversized public OpenAI Responses without entering passthrough" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      oversized =
        [
          "event: response.created\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.created",
            "response" => %{
              "id" => "resp_public_oversized_keepalive",
              "tools" => [
                %{
                  "type" => "function",
                  "name" => "synthetic_tool",
                  "description" => String.duplicate("synthetic description ", 450_000)
                }
              ]
            }
          })
        ]
        |> IO.iodata_to_binary()

      split_at = StreamProtocol.max_incomplete_sse_block_bytes() + 1
      first = binary_part(oversized, 0, split_at)
      second = binary_part(oversized, split_at, byte_size(oversized) - split_at)

      assert {failure, state} =
               DownstreamStream.normalize_data(first, "/v1/responses", opts, state)

      assert [%{"event" => "error"}] = public_sse_events(failure)
      refute failure =~ "synthetic description"
      assert DownstreamStream.keepalive_allowed?(state)
      assert DownstreamStream.terminal_outcome(state) == {:failed, nil}

      assert {"", state} =
               DownstreamStream.normalize_data(second, "/v1/responses", opts, state)

      assert DownstreamStream.keepalive_allowed?(state)

      assert {"", state} =
               DownstreamStream.normalize_data("\n\n", "/v1/responses", opts, state)

      assert DownstreamStream.keepalive_allowed?(state)
    end

    test "buffers large public OpenAI Responses terminal output until complete" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      terminal =
        [
          "event: response.completed\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.completed",
            "response" => %{
              "id" => "resp_public_large_terminal",
              "status" => "completed",
              "output" => [
                %{
                  "type" => "message",
                  "content" => [
                    %{
                      "type" => "output_text",
                      "text" => String.duplicate("large terminal text ", 450_000)
                    }
                  ]
                }
              ],
              "usage" => %{"input_tokens" => 7, "output_tokens" => 5, "total_tokens" => 12}
            }
          })
        ]
        |> IO.iodata_to_binary()

      assert byte_size(terminal) > StreamProtocol.max_incomplete_sse_block_bytes()

      split_at = StreamProtocol.max_incomplete_sse_block_bytes() + 1
      first = binary_part(terminal, 0, split_at)
      second = binary_part(terminal, split_at, byte_size(terminal) - split_at)

      assert {"", state} =
               DownstreamStream.normalize_data(first, "/v1/responses", opts, state)

      assert DownstreamStream.terminal_outcome(state) == nil

      assert {chunk, state} =
               DownstreamStream.normalize_data(second, "/v1/responses", opts, state)

      # A terminal-only stream is opened and its message announced before the
      # terminal, in the order the SDK stream helpers require (findings#254).
      assert Enum.map(public_sse_events(chunk), & &1["event"]) == [
               "response.created",
               "response.output_item.added",
               "response.content_part.added",
               "response.output_text.delta",
               "response.output_text.done",
               "response.content_part.done",
               "response.output_item.done",
               "response.completed"
             ]

      assert chunk =~ "large terminal text"
      assert DownstreamStream.terminal_outcome(state) == :completed
      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end

    test "characterizes terminal-only public OpenAI Responses completion" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      completed =
        sse_event("response.completed", %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_terminal_only", "status" => "completed"}
        })

      assert {chunk, state} =
               DownstreamStream.normalize_data(completed, "/v1/responses", opts, state)

      assert [%{"event" => "response.created"}, %{"event" => "response.completed"}] =
               public_sse_events(chunk)

      assert DownstreamStream.terminal_outcome(state) == :completed
      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end

    test "treats done marker after visible public Responses data as completed" do
      opts = public_responses_stream_opts()
      state = DownstreamStream.initial_state(:relay, opts)

      stream =
        [
          sse_event("response.output_text.delta", %{
            "type" => "response.output_text.delta",
            "delta" => "visible answer"
          }),
          "data: [DONE]\n\n"
        ]
        |> IO.iodata_to_binary()

      assert {chunk, state} =
               DownstreamStream.normalize_data(stream, "/v1/responses", opts, state)

      assert [%{"event" => "response.output_text.delta"}] = public_sse_events(chunk)
      assert DownstreamStream.terminal_outcome(state) == :completed

      assert DownstreamStream.terminal_missing_interruption_reason(state, :interrupted) ==
               :interrupted

      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end

    test "buffers failure-coded large public OpenAI Responses safely until complete" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      terminal =
        [
          "event: response.incomplete\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.incomplete",
            "response" => %{
              "id" => "resp_public_large_failed_incomplete",
              "status" => "incomplete",
              "output" => [
                %{
                  "type" => "message",
                  "content" => [
                    %{
                      "type" => "output_text",
                      "text" => String.duplicate("large incomplete text ", 450_000)
                    }
                  ]
                }
              ],
              "incomplete_details" => %{"reason" => "context_length_exceeded"}
            }
          })
        ]
        |> IO.iodata_to_binary()

      assert byte_size(terminal) > StreamProtocol.max_incomplete_sse_block_bytes()

      split_at = StreamProtocol.max_incomplete_sse_block_bytes() + 1
      first = binary_part(terminal, 0, split_at)
      second = binary_part(terminal, split_at, byte_size(terminal) - split_at)

      assert {"", state} =
               DownstreamStream.normalize_data(first, "/v1/responses", opts, state)

      assert DownstreamStream.terminal_outcome(state) == nil

      assert {chunk, state} =
               DownstreamStream.normalize_data(second, "/v1/responses", opts, state)

      assert [%{"event" => "response.created"}, %{"event" => "response.failed", "data" => data}] = public_sse_events(chunk)
      assert data["error"]["code"] == "context_length_exceeded"
      assert data["error"]["message"] == "upstream request failed"
      refute chunk =~ "large incomplete text"

      assert {:failed, %{code: "context_length_exceeded"}} =
               DownstreamStream.terminal_outcome(state)

      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end

    test "sanitizes specific provider errors after buffering large Responses failures" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      terminal =
        [
          "event: response.failed\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.failed",
            "response" => %{
              "id" => "resp_public_large_failed_with_specific_code",
              "status" => "failed",
              "output" => [
                %{
                  "type" => "message",
                  "content" => [
                    %{
                      "type" => "output_text",
                      "text" => String.duplicate("large failed text ", 500_000)
                    }
                  ]
                }
              ],
              "error" => %{
                "type" => "invalid_request_error",
                "code" => "context_length_exceeded"
              }
            },
            "error" => %{
              "type" => "invalid_request_error",
              "code" => "context_length_exceeded"
            }
          })
        ]
        |> IO.iodata_to_binary()

      assert byte_size(terminal) > StreamProtocol.max_incomplete_sse_block_bytes()

      split_at = StreamProtocol.max_incomplete_sse_block_bytes() + 1
      first = binary_part(terminal, 0, split_at)
      second = binary_part(terminal, split_at, byte_size(terminal) - split_at)

      assert {"", state} =
               DownstreamStream.normalize_data(first, "/v1/responses", opts, state)

      assert DownstreamStream.terminal_outcome(state) == nil

      assert {chunk, state} =
               DownstreamStream.normalize_data(second, "/v1/responses", opts, state)

      assert [%{"event" => "response.created"}, %{"event" => "response.failed", "data" => data}] = public_sse_events(chunk)
      assert data["error"]["code"] == "context_length_exceeded"
      assert data["error"]["message"] == "upstream request failed"
      refute chunk =~ "invalid_request_error"

      assert {:failed, %{code: "context_length_exceeded"}} =
               DownstreamStream.terminal_outcome(state)

      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end

    test "keeps a top-level public Responses terminal error independent from the nested fallback" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      failed =
        sse_event("response.failed", %{
          "type" => "response.failed",
          "response" => %{
            "id" => "resp_public_failed_top_level_error",
            "status" => "failed"
          },
          "error" => %{
            "type" => "invalid_request_error",
            "code" => "context_length_exceeded"
          }
        })

      assert {chunk, state} =
               DownstreamStream.normalize_data(failed, "/v1/responses", opts, state)

      assert [%{"event" => "response.created"}, %{"event" => "response.failed", "data" => data}] = public_sse_events(chunk)
      assert data["error"]["code"] == "context_length_exceeded"

      assert {:failed, failure} = DownstreamStream.terminal_outcome(state)
      assert failure.event_type == "response.failed"

      assert data["response"]["error"] == %{
               "code" => "upstream_error",
               "message" => "upstream request failed",
               "type" => "server_error"
             }

      assert failure.code == "context_length_exceeded"
    end

    test "keeps a headerless top-level public Responses terminal error independent from the nested fallback" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      failed =
        "data: " <>
          CodexPooler.JSON.encode!(%{
            "type" => "response.failed",
            "response" => %{
              "id" => "resp_public_failed_headerless_top_level_error",
              "status" => "failed"
            },
            "error" => %{
              "type" => "invalid_request_error",
              "code" => "context_length_exceeded"
            }
          }) <> "\n\n"

      assert {chunk, state} =
               DownstreamStream.normalize_data(failed, "/v1/responses", opts, state)

      assert [%{"event" => "response.created"}, %{"event" => "response.failed", "data" => data}] = public_sse_events(chunk)

      assert data == %{
               "type" => "response.failed",
               "sequence_number" => 1,
               "error" => %{
                 "code" => "context_length_exceeded",
                 "message" => "upstream request failed",
                 "type" => "server_error"
               },
               "response" => %{
                 "id" => "resp_public_failed_headerless_top_level_error",
                 "created_at" => 0,
                 "status" => "failed",
                 "error" => %{
                   "code" => "upstream_error",
                   "message" => "upstream request failed",
                   "type" => "server_error"
                 },
                 "incomplete_details" => nil,
                 "model" => "unknown",
                 "object" => "response",
                 "output" => [],
                 "output_text" => "",
                 "instructions" => nil,
                 "metadata" => nil,
                 "parallel_tool_calls" => false,
                 "tool_choice" => "auto",
                 "tools" => [],
                 "usage" => nil,
                 "temperature" => nil,
                 "top_p" => nil
               }
             }

      assert {:failed, failure} = DownstreamStream.terminal_outcome(state)
      assert failure.code == "context_length_exceeded"
      assert failure.upstream_code == "context_length_exceeded"
    end

    test "keeps nested-only public Responses failure classification nested-first" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      failed =
        sse_event("response.failed", %{
          "type" => "response.failed",
          "response" => %{
            "id" => "resp_public_failed_nested_only",
            "status" => "failed",
            "error" => %{
              "type" => "invalid_request_error",
              "code" => "nested_safe_code"
            }
          }
        })

      assert {chunk, state} =
               DownstreamStream.normalize_data(failed, "/v1/responses", opts, state)

      assert [%{"event" => "response.created"}, %{"event" => "response.failed", "data" => data}] = public_sse_events(chunk)
      refute Map.has_key?(data, "error")
      assert data["response"]["error"]["code"] == "nested_safe_code"

      assert {:failed, failure} = DownstreamStream.terminal_outcome(state)
      assert failure.code == "nested_safe_code"
      assert failure.upstream_code == "nested_safe_code"
    end

    test "keeps genuine dual public Responses failure classification nested-first" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      failed =
        sse_event("response.failed", %{
          "type" => "response.failed",
          "error" => %{
            "type" => "invalid_request_error",
            "code" => "top_safe_code"
          },
          "response" => %{
            "id" => "resp_public_failed_dual",
            "status" => "failed",
            "error" => %{
              "type" => "invalid_request_error",
              "code" => "nested_safe_code"
            }
          }
        })

      assert {chunk, state} =
               DownstreamStream.normalize_data(failed, "/v1/responses", opts, state)

      assert [%{"event" => "response.created"}, %{"event" => "response.failed", "data" => data}] = public_sse_events(chunk)
      assert data["error"]["code"] == "top_safe_code"
      assert data["response"]["error"]["code"] == "nested_safe_code"

      assert {:failed, failure} = DownstreamStream.terminal_outcome(state)
      assert failure.code == "nested_safe_code"
      assert failure.upstream_code == "nested_safe_code"
    end

    test "synthesizes a sanitized terminal failure without a public response object" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      created =
        sse_event("response.created", %{
          "type" => "response.created",
          "response" => %{"id" => "resp_public_interrupted", "status" => "in_progress"}
        })

      assert {created_chunk, state} =
               DownstreamStream.normalize_data(created, "/v1/responses", opts, state)

      assert created_chunk =~ "event: response.created\n"

      assert {failure, state} =
               DownstreamStream.synthetic_terminal_failure(
                 state,
                 "cookie=raw-upstream-reason"
               )

      assert [%{"event" => "error", "data" => data}] = public_sse_events(failure)
      assert data["type"] == "error"
      assert data["code"] == "server_error"
      assert data["error"]["type"] == "server_error"
      assert data["error"]["code"] == "server_error"
      assert data["param"] == nil
      assert data["error"]["param"] == nil
      refute Map.has_key?(data, "response")

      assert data["error"]["message"] ==
               "upstream request failed: stream interrupted before terminal response event"

      refute CodexPooler.JSON.encode!(data) =~ "raw-upstream-reason"

      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end

    test "tags terminal-missing interruptions only after visible public Responses data" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      reason = %Finch.TransportError{reason: :closed}
      state = DownstreamStream.initial_state(:relay, opts)

      created =
        sse_event("response.created", %{
          "type" => "response.created",
          "response" => %{"id" => "resp_public_tagged", "status" => "in_progress"}
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(created, "/v1/responses", opts, state)

      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) ==
               {:upstream_stream_interrupted, reason}
    end

    test "preserves idle timeout reasons after visible public Responses data" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      transport_error = %Finch.TransportError{reason: :timeout}
      reason = {:upstream_idle_timeout, transport_error}
      state = DownstreamStream.initial_state(:relay, opts)

      created =
        sse_event("response.created", %{
          "type" => "response.created",
          "response" => %{"id" => "resp_public_timeout", "status" => "in_progress"}
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(created, "/v1/responses", opts, state)

      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) == reason
    end

    test "does not tag terminal-missing interruptions before visible public Responses data" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      reason = %Finch.TransportError{reason: :closed}
      state = DownstreamStream.initial_state(:relay, opts)

      incomplete =
        [
          "event: response.created\n",
          "data: ",
          CodexPooler.JSON.encode!(%{
            "type" => "response.created",
            "response" => %{"id" => "resp_public_incomplete", "status" => "in_progress"}
          })
        ]
        |> IO.iodata_to_binary()

      assert {"", state} =
               DownstreamStream.normalize_data(incomplete, "/v1/responses", opts, state)

      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) == reason

      keepalive_only_state = DownstreamStream.initial_state(:relay, opts)

      assert {"", keepalive_only_state} =
               DownstreamStream.normalize_data(
                 ": keepalive\n\n",
                 "/v1/responses",
                 opts,
                 keepalive_only_state
               )

      assert DownstreamStream.terminal_missing_interruption_reason(keepalive_only_state, reason) ==
               reason
    end

    test "does not tag terminal-missing interruptions for terminal or non-public states" do
      reason = %Finch.TransportError{reason: :closed}

      responses_opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      terminal_state = DownstreamStream.initial_state(:relay, responses_opts)

      completed =
        sse_event("response.completed", %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_public_completed", "status" => "completed"}
        })

      assert {_chunk, terminal_state} =
               DownstreamStream.normalize_data(
                 completed,
                 "/v1/responses",
                 responses_opts,
                 terminal_state
               )

      assert DownstreamStream.terminal_missing_interruption_reason(terminal_state, reason) ==
               reason

      chat_opts =
        RequestOptions.build(
          %{public_openai_chat_stream: true, openai_chat_payload: %{"model" => "gpt-example"}},
          "/v1/chat/completions",
          %{"stream" => true}
        )

      chat_state = DownstreamStream.initial_state(:relay, chat_opts)
      assert DownstreamStream.terminal_missing_interruption_reason(chat_state, reason) == reason

      backend_opts =
        RequestOptions.build(%{}, "/backend-api/codex/responses", %{"stream" => true})

      backend_state = DownstreamStream.initial_state(:relay, backend_opts)

      assert DownstreamStream.terminal_missing_interruption_reason(backend_state, reason) ==
               reason
    end

    test "tags terminal-missing interruptions after visible public Chat data" do
      opts =
        RequestOptions.build(
          %{public_openai_chat_stream: true, openai_chat_payload: %{"model" => "gpt-example"}},
          "/v1/chat/completions",
          %{"stream" => true}
        )

      reason = %Finch.TransportError{reason: :closed}
      state = DownstreamStream.initial_state(:relay, opts)

      delta =
        sse_event("response.output_text.delta", %{
          "type" => "response.output_text.delta",
          "delta" => "visible chat answer"
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(delta, "/v1/chat/completions", opts, state)

      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) ==
               {:upstream_stream_interrupted, reason}
    end

    test "synthesizes one nested public Chat terminal after visible data" do
      opts =
        RequestOptions.build(
          %{public_openai_chat_stream: true, openai_chat_payload: %{"model" => "gpt-example"}},
          "/v1/chat/completions",
          %{"stream" => true}
        )

      reason = %Finch.TransportError{reason: :closed}
      state = DownstreamStream.initial_state(:relay, opts)

      delta =
        sse_event("response.output_text.delta", %{
          "type" => "response.output_text.delta",
          "delta" => "visible chat answer"
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(delta, "/v1/chat/completions", opts, state)

      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) ==
               {:upstream_stream_interrupted, reason}

      assert {failure, state} =
               DownstreamStream.synthetic_terminal_failure(state, reason)

      assert chat_sse_chunks(failure) == [
               %{
                 "error" => %{
                   "message" => "upstream request failed: stream interrupted before terminal response event",
                   "type" => "server_error",
                   "code" => "server_error",
                   "param" => nil
                 }
               }
             ]

      refute failure =~ "data: [DONE]"
      refute failure =~ "finish_reason"
      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, reason)
    end

    test "does not synthesize public Chat terminals before visible data even with bridge state" do
      opts =
        RequestOptions.build(
          %{public_openai_chat_stream: true, openai_chat_payload: %{"model" => "gpt-example"}},
          "/v1/chat/completions",
          %{"stream" => true}
        )

      reason = %Finch.TransportError{reason: :closed}
      state = DownstreamStream.initial_state(:relay, opts, :websocket_bridge)

      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) == reason
      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, reason)
    end

    test "tags terminal-missing interruptions after public Chat tool and moderation chunks" do
      opts =
        RequestOptions.build(
          %{public_openai_chat_stream: true, openai_chat_payload: %{"model" => "gpt-example"}},
          "/v1/chat/completions",
          %{"stream" => true}
        )

      reason = %Finch.TransportError{reason: :closed}

      visible_events = [
        sse_event("response.output_item.added", %{
          "type" => "response.output_item.added",
          "item" => %{"type" => "function_call", "name" => "lookup", "arguments" => ""}
        }),
        sse_event("response.moderation.completed", %{
          "type" => "response.moderation.completed",
          "moderation" => %{"input" => %{}, "output" => %{}}
        })
      ]

      for event <- visible_events do
        state = DownstreamStream.initial_state(:relay, opts)

        assert {chunk, state} =
                 DownstreamStream.normalize_data(event, "/v1/chat/completions", opts, state)

        assert chunk != ""

        assert DownstreamStream.terminal_missing_interruption_reason(state, reason) ==
                 {:upstream_stream_interrupted, reason}
      end
    end

    test "keeps the outcome of a public Chat terminal split across chunks" do
      opts =
        RequestOptions.build(
          %{public_openai_chat_stream: true, openai_chat_payload: %{"model" => "gpt-example"}},
          "/v1/chat/completions",
          %{"stream" => true}
        )

      outcome = fn type, payload ->
        event = sse_event(type, Map.put(payload, "type", type))
        half = div(byte_size(event), 2)
        <<first::binary-size(^half), second::binary>> = event
        {_chunk, state} = DownstreamStream.normalize_data(first, "/v1/chat/completions", opts, DownstreamStream.initial_state(:relay, opts))
        assert DownstreamStream.terminal_outcome(state) == nil
        {_chunk, state} = DownstreamStream.normalize_data(second, "/v1/chat/completions", opts, state)
        DownstreamStream.terminal_outcome(state)
      end

      error = %{"type" => "server_error", "code" => "server_error", "message" => "synthetic"}
      assert {:failed, %{code: "server_error"}} = outcome.("response.failed", %{"response" => %{"status" => "failed", "error" => error}})
      assert {:failed, %{code: "server_error"}} = outcome.("error", %{"error" => error})
      assert outcome.("response.completed", %{"response" => %{"status" => "completed"}}) == :completed
      assert outcome.("response.incomplete", %{"response" => %{"status" => "incomplete", "incomplete_details" => %{"reason" => "max_output_tokens"}}}) == :incomplete
    end

    test "does not tag terminal-missing interruptions after a public Chat terminal" do
      opts =
        RequestOptions.build(
          %{public_openai_chat_stream: true, openai_chat_payload: %{"model" => "gpt-example"}},
          "/v1/chat/completions",
          %{"stream" => true}
        )

      reason = %Finch.TransportError{reason: :closed}
      state = DownstreamStream.initial_state(:relay, opts)

      stream =
        [
          sse_event("response.output_text.delta", %{
            "type" => "response.output_text.delta",
            "delta" => "visible chat answer"
          }),
          sse_event("response.failed", %{
            "type" => "response.failed",
            "response" => %{"status" => "failed"}
          })
        ]
        |> IO.iodata_to_binary()

      assert {_chunk, state} =
               DownstreamStream.normalize_data(stream, "/v1/chat/completions", opts, state)

      assert DownstreamStream.terminal_missing_interruption_reason(state, reason) == reason
    end

    test "does not reuse a response id observed on a response-bearing nonterminal event" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      delta =
        sse_event("response.output_text.delta", %{
          "type" => "response.output_text.delta",
          "delta" => "partial public text",
          "response" => %{"id" => "resp_from_delta"}
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(delta, "/v1/responses", opts, state)

      assert {failure, _state} =
               DownstreamStream.synthetic_terminal_failure(state, :upstream_interrupted)

      assert [%{"event" => "error", "data" => data}] = public_sse_events(failure)
      assert data["type"] == "error"
      assert data["code"] == "server_error"
      assert data["error"]["code"] == "server_error"
      refute Map.has_key?(data, "response")
      refute CodexPooler.JSON.encode!(data) =~ "resp_from_delta"

      assert data["error"]["message"] ==
               "upstream request failed: stream interrupted before terminal response event"
    end

    test "does not synthesize after an upstream terminal has already been observed" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      failed =
        sse_event("response.failed", %{
          "type" => "response.failed",
          "response" => %{
            "id" => "resp_already_failed",
            "status" => "failed",
            "error" => %{"code" => "server_error", "message" => "synthetic terminal"}
          },
          "error" => %{"code" => "server_error", "message" => "synthetic terminal"}
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(failed, "/v1/responses", opts, state)

      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end

    test "does not synthesize for keepalive comments or malformed non-response data" do
      opts =
        RequestOptions.build(
          %{public_openai_responses_stream: true},
          "/v1/responses",
          %{"stream" => true}
        )

      state = DownstreamStream.initial_state(:relay, opts)

      assert {"", state} =
               DownstreamStream.normalize_data(": keepalive\n\n", "/v1/responses", opts, state)

      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)

      assert {"", state} =
               DownstreamStream.normalize_data(
                 "not-json-and-not-sse\n\n",
                 "/v1/responses",
                 opts,
                 state
               )

      assert {nil, ^state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)
    end
  end

  describe "public_openai_responses_stream_metadata/1" do
    test "summarizes normal public Responses stream completion without raw text" do
      opts = public_responses_stream_opts()
      state = DownstreamStream.initial_state(:relay, opts)

      stream =
        [
          sse_event("response.created", %{
            "type" => "response.created",
            "response" => %{"id" => "resp_summary_normal", "status" => "in_progress"}
          }),
          sse_event("response.output_text.delta", %{
            "type" => "response.output_text.delta",
            "delta" => "visible answer"
          }),
          sse_event("response.output_text.done", %{
            "type" => "response.output_text.done",
            "text" => "visible answer"
          }),
          sse_event("response.output_item.done", %{
            "type" => "response.output_item.done",
            "item" => %{"type" => "message", "id" => "msg_1"}
          }),
          sse_event("response.completed", %{
            "type" => "response.completed",
            "response" => %{"id" => "resp_summary_normal", "status" => "completed"}
          })
        ]
        |> IO.iodata_to_binary()

      assert {_chunk, state} =
               DownstreamStream.normalize_data(stream, "/v1/responses", opts, state)

      assert summary = public_responses_stream_summary(state)

      assert %{
               "schema_version" => 1,
               "mode" => "normalized",
               "created_seen" => true,
               "visible_seen" => true,
               "delta_count" => 1,
               "delta_bytes" => 14,
               "text_done_count" => 1,
               "text_done_bytes" => 14,
               "item_done_count" => 1,
               "terminal_seen" => true,
               "terminal_kind" => "completed",
               "terminal_status" => "completed",
               "finish_class" => "completed",
               "synthetic_terminal_sent" => false,
               "source_chunk_count" => 1,
               "stream_bytes" => stream_bytes,
               "relay_bytes" => relay_bytes,
               "passthrough_seen" => false
             } = summary

      assert stream_bytes == byte_size(stream)
      assert relay_bytes > 0
      refute CodexPooler.JSON.encode!(summary) =~ "visible answer"
    end

    test "summarizes terminal-only public Responses completion" do
      opts = public_responses_stream_opts()
      state = DownstreamStream.initial_state(:relay, opts)

      completed =
        sse_event("response.completed", %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_summary_terminal_only", "status" => "completed"}
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(completed, "/v1/responses", opts, state)

      assert %{
               "created_seen" => true,
               "delta_count" => 0,
               "text_done_count" => 0,
               "terminal_seen" => true,
               "terminal_kind" => "completed",
               "finish_class" => "completed"
             } = public_responses_stream_summary(state)
    end

    test "summarizes empty-output terminal public Responses completion" do
      opts = public_responses_stream_opts()
      state = DownstreamStream.initial_state(:relay, opts)

      stream =
        [
          sse_event("response.created", %{
            "type" => "response.created",
            "response" => %{"id" => "resp_summary_empty", "status" => "in_progress"}
          }),
          sse_event("response.completed", %{
            "type" => "response.completed",
            "response" => %{
              "id" => "resp_summary_empty",
              "status" => "completed",
              "output" => []
            }
          })
        ]
        |> IO.iodata_to_binary()

      assert {_chunk, state} =
               DownstreamStream.normalize_data(stream, "/v1/responses", opts, state)

      assert %{
               "created_seen" => true,
               "visible_seen" => true,
               "delta_count" => 0,
               "text_done_count" => 0,
               "terminal_kind" => "completed",
               "terminal_status" => "completed"
             } = public_responses_stream_summary(state)
    end

    test "summarizes failed and incomplete public Responses terminal events" do
      failed_summary =
        normalize_public_responses_summary(
          sse_event("response.failed", %{
            "type" => "response.failed",
            "response" => %{"id" => "resp_summary_failed", "status" => "failed"},
            "error" => %{"code" => "server_error"}
          })
        )

      assert %{
               "terminal_seen" => true,
               "terminal_kind" => "failed",
               "terminal_status" => "failed",
               "finish_class" => "failed"
             } = failed_summary

      incomplete_summary =
        normalize_public_responses_summary(
          sse_event("response.incomplete", %{
            "type" => "response.incomplete",
            "response" => %{
              "id" => "resp_summary_incomplete",
              "status" => "incomplete",
              "incomplete_details" => %{"reason" => "max_output_tokens"}
            }
          })
        )

      assert %{
               "terminal_seen" => true,
               "terminal_kind" => "incomplete",
               "terminal_status" => "incomplete",
               "finish_class" => "incomplete"
             } = incomplete_summary
    end

    test "summarizes synthetic terminal failure metadata" do
      opts = public_responses_stream_opts()
      state = DownstreamStream.initial_state(:relay, opts)

      created =
        sse_event("response.created", %{
          "type" => "response.created",
          "response" => %{"id" => "resp_summary_synthetic", "status" => "in_progress"}
        })

      assert {_chunk, state} =
               DownstreamStream.normalize_data(created, "/v1/responses", opts, state)

      assert {_failure, state} = DownstreamStream.synthetic_terminal_failure(state, :interrupted)

      assert %{
               "created_seen" => true,
               "terminal_seen" => true,
               "terminal_kind" => "failed",
               "terminal_status" => "failed",
               "finish_class" => "failed",
               "synthetic_terminal_sent" => true
             } = public_responses_stream_summary(state)
    end

    test "keeps large multi-delta stream summary bounded without joined text" do
      opts = public_responses_stream_opts()
      state = DownstreamStream.initial_state(:relay, opts)
      delta = String.duplicate("bounded-delta-", 200)

      stream =
        1..20
        |> Enum.map(fn _index ->
          sse_event("response.output_text.delta", %{
            "type" => "response.output_text.delta",
            "delta" => delta
          })
        end)
        |> Kernel.++([
          sse_event("response.completed", %{
            "type" => "response.completed",
            "response" => %{"id" => "resp_summary_large", "status" => "completed"}
          })
        ])
        |> IO.iodata_to_binary()

      assert {_chunk, state} =
               DownstreamStream.normalize_data(stream, "/v1/responses", opts, state)

      assert summary = public_responses_stream_summary(state)

      assert summary["delta_count"] == 20
      assert summary["delta_bytes"] == 20 * byte_size(delta)
      assert summary["stream_bytes"] == byte_size(stream)
      assert map_size(summary) == 18
      refute CodexPooler.JSON.encode!(summary) =~ "bounded-delta"
    end

    test "keeps malformed and incomplete stream summaries bounded and safe" do
      opts = public_responses_stream_opts()
      state = DownstreamStream.initial_state(:relay, opts)

      incomplete =
        ~s(event: response.output_text.delta\ndata: {"type":"response.output_text.delta","delta":"raw hidden)

      assert {"", state} =
               DownstreamStream.normalize_data(incomplete, "/v1/responses", opts, state)

      assert %{
               "delta_count" => 0,
               "source_chunk_count" => 1,
               "stream_bytes" => stream_bytes,
               "relay_bytes" => 0,
               "terminal_seen" => false
             } = summary = public_responses_stream_summary(state)

      assert stream_bytes == byte_size(incomplete)
      assert map_size(summary) == 18
      refute CodexPooler.JSON.encode!(summary) =~ "raw hidden"

      malformed = "event: response.unknown\ndata: {not-json}\n\n"

      assert {_chunk, state} =
               DownstreamStream.normalize_data(malformed, "/v1/responses", opts, state)

      assert %{
               "delta_count" => 0,
               "source_chunk_count" => 2,
               "stream_bytes" => stream_bytes,
               "terminal_seen" => false
             } = summary = public_responses_stream_summary(state)

      assert stream_bytes == byte_size(incomplete) + byte_size(malformed)
      assert map_size(summary) == 18
      refute CodexPooler.JSON.encode!(summary) =~ "not-json"
    end
  end

  defp public_sse_events(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.flat_map(fn block ->
      case public_sse_event(block) do
        nil -> []
        event -> [event]
      end
    end)
  end

  defp public_sse_event(block) do
    lines = String.split(block, "\n")
    event = lines |> Enum.find(&String.starts_with?(&1, "event: ")) |> strip_sse_prefix("event: ")
    data = lines |> Enum.find(&String.starts_with?(&1, "data: ")) |> strip_sse_prefix("data: ")

    if is_binary(event) and is_binary(data) and data != "[DONE]" do
      %{"event" => event, "data" => CodexPooler.JSON.decode!(data)}
    end
  end

  defp strip_sse_prefix(nil, _prefix), do: nil
  defp strip_sse_prefix(line, prefix), do: String.replace_prefix(line, prefix, "")

  defp chat_sse_chunks(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.flat_map(fn
      "data: [DONE]" -> []
      "data: " <> data -> [CodexPooler.JSON.decode!(data)]
      _block -> []
    end)
  end

  defp sse_event(event, payload) do
    "event: " <> event <> "\n" <> "data: " <> CodexPooler.JSON.encode!(payload) <> "\n\n"
  end

  defp public_responses_stream_opts do
    RequestOptions.build(
      %{public_openai_responses_stream: true},
      "/v1/responses",
      %{"stream" => true}
    )
  end

  defp public_responses_stream_summary(state) do
    assert %{"public_openai_responses_stream" => summary} =
             DownstreamStream.public_openai_responses_stream_metadata(state)

    summary
  end

  defp normalize_public_responses_summary(stream) do
    opts = public_responses_stream_opts()
    state = DownstreamStream.initial_state(:relay, opts)

    assert {_chunk, state} = DownstreamStream.normalize_data(stream, "/v1/responses", opts, state)

    public_responses_stream_summary(state)
  end

  defp attach_stream_buffer_telemetry do
    handler_id = {__MODULE__, self(), System.unique_integer([:positive])}
    parent = self()

    :telemetry.attach(
      handler_id,
      [:codex_pooler, :gateway, :stream_buffer, :oversized],
      fn event, measurements, metadata, _config ->
        send(parent, {event, measurements, metadata})
      end,
      :ok
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end
end
