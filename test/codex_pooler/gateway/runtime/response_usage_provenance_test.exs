defmodule CodexPooler.Gateway.Runtime.Finalization.ResponseUsageProvenanceTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Gateway.Runtime.Finalization.ResponseUsage

  @usage %{"input_tokens" => 10, "output_tokens" => 2, "total_tokens" => 12}
  @nested %{"input_tokens" => 1_000, "output_tokens" => 200, "total_tokens" => 1_200}

  test "reasoning is a subset of output across JSON, SSE and websocket aggregates" do
    for output <- [0, 2], reasoning <- Enum.uniq([0, output, output + 1]), shape <- [:flat, :nested] do
      usage = %{@usage | "output_tokens" => output, "total_tokens" => 10 + output}

      usage =
        case shape do
          :flat -> Map.put(usage, "reasoning_tokens", reasoning)
          :nested -> Map.put(usage, "output_tokens_details", %{"reasoning_tokens" => reasoning})
        end

      response = %{"status" => "completed", "usage" => usage}
      event = %{"type" => "response.completed", "response" => response}

      for parsed <- [
            ResponseUsage.from_json(CodexPooler.JSON.encode!(response)),
            ResponseUsage.from_sse(sse(event)),
            ResponseUsage.from_websocket_body(CodexPooler.JSON.encode!(event))
          ] do
        if reasoning <= output do
          assert %{status: "usage_known", reasoning_tokens: ^reasoning, output_tokens: ^output} = parsed
        else
          assert %{status: "usage_unknown", source: "invalid_usage_tokens"} = parsed
          refute Map.has_key?(parsed, :reasoning_tokens)
        end
      end
    end
  end

  test "complete envelopes cannot borrow counters from null, arrays or nested fields" do
    for event <- [
          %{"usage" => nil, "other" => @nested},
          %{"usage" => [@nested]},
          %{"output" => [%{"usage" => @nested}]},
          %{"usage" => nil, "response" => %{"usage" => @nested}}
        ],
        parse <- [&ResponseUsage.from_sse/1, &ResponseUsage.from_websocket_body/1] do
      assert %{status: "usage_unknown"} = parse.(sse(event))
    end
  end

  test "complete aggregate counters and tier outrank nested counter-shaped objects" do
    event = %{
      "service_tier" => "default",
      "usage" => @usage,
      "z" => %{"usage" => @nested, "service_tier" => "priority"}
    }

    for parse <- [&ResponseUsage.from_sse/1, &ResponseUsage.from_websocket_body/1] do
      assert %{total_tokens: 12, service_tier: "default"} = parse.(sse(event))
    end
  end

  test "strict stream counters reject impossible token subsets" do
    for usage <- [
          Map.put(@usage, "cached_input_tokens", 11),
          Map.merge(@usage, %{"cached_input_tokens" => 6, "cache_write_tokens" => 5}),
          Map.merge(@usage, %{"cached_input_tokens" => 6, "cache_write_tokens_details" => %{"ttl_30m_tokens" => 2, "ttl_12h_tokens" => 3}}),
          Map.put(@usage, "reasoning_tokens", 3)
        ] do
      assert %{status: "usage_unknown", source: "invalid_usage_tokens"} =
               ResponseUsage.from_stream_event(%{"usage" => usage})
    end
  end

  test "cache writes use one breakdown and distinguish unreported from a reported zero" do
    root = %{"ttl_30m_tokens" => 4, "ttl_12h_tokens" => 2}

    for {fields, expected} <- [
          {%{"cache_write_tokens_details" => %{"other" => 7}}, :absent},
          {%{"cache_write_tokens_details" => %{"ttl_30m_tokens" => 0, "ttl_12h_tokens" => 0}}, 0},
          {%{"cache_write_tokens_details" => %{"ttl_12h_tokens" => 3, "other" => 7}}, 3},
          {%{"input_tokens_details" => %{"cache_write_tokens_details" => nil}, "cache_write_tokens_details" => root}, 6},
          {%{"input_tokens_details" => %{"cache_write_tokens_details" => %{}}, "cache_write_tokens_details" => root}, 6},
          {%{"input_tokens_details" => %{"cache_write_tokens_details" => %{"other" => 7}}, "cache_write_tokens_details" => root}, 6},
          {%{"input_tokens_details" => %{"cache_write_tokens_details" => %{"ttl_12h_tokens" => 0}}, "cache_write_tokens_details" => root}, 0},
          {%{"input_tokens_details" => %{"cache_write_tokens_details" => %{"ttl_30m_tokens" => 2}}, "cache_write_tokens_details" => root}, 2},
          {%{"prompt_tokens_details" => %{"cache_write_tokens" => 1}, "cache_write_tokens_details" => root}, 1},
          {%{"cache_write_tokens" => 0, "cache_write_tokens_details" => %{"ttl_12h_tokens" => -1}}, 0}
        ] do
      envelope = %{"usage" => Map.merge(@usage, fields)}

      for parsed <- [ResponseUsage.from_decoded(envelope), ResponseUsage.from_websocket_body(CodexPooler.JSON.encode!(envelope))] do
        assert parsed.status == "usage_known"
        assert Map.get(parsed, :cache_write_tokens, :absent) == expected
      end
    end
  end

  test "malformed reported cache writes cannot be replaced by a partial sum or a lower-priority source" do
    valid = %{"ttl_30m_tokens" => 2, "ttl_12h_tokens" => 3}

    for invalid <- [nil, -1, 1.5, "2", true],
        fields <- [
          %{"cache_write_tokens" => invalid, "cache_write_tokens_details" => valid},
          %{"input_tokens_details" => %{"cache_write_tokens_details" => Map.put(valid, "ttl_12h_tokens", invalid)}, "cache_write_tokens_details" => valid}
        ] do
      assert %{status: "usage_unknown", source: "invalid_usage_tokens"} = ResponseUsage.from_stream_event(%{"usage" => Map.merge(@usage, fields)})
    end

    assert %{status: "usage_unknown", source: "invalid_usage_tokens"} = ResponseUsage.from_stream_event(%{"usage" => Map.put(@usage, "cache_write_tokens_details", [])})
  end

  test "root aggregate usage cannot borrow a nested response service tier" do
    for tier <- [nil, "priority"] do
      event = %{
        "usage" => @usage,
        "service_tier" => tier,
        "response" => %{"service_tier" => "flex", "usage" => @nested}
      }

      assert %{total_tokens: 12, service_tier: ^tier} = ResponseUsage.from_stream_event(event)
    end
  end

  test "a terminal aggregate is not replaced by a later progress event" do
    body =
      sse(%{"type" => "response.completed", "usage" => @usage}) <>
        sse(%{"type" => "response.in_progress", "usage" => @nested})

    assert %{total_tokens: 12} = ResponseUsage.from_sse(body)
    assert %{total_tokens: 12} = ResponseUsage.from_websocket_body(body)
  end

  test "malformed terminal records cannot reuse previous progress usage" do
    progress = sse(%{"type" => "response.in_progress", "usage" => @usage})

    for terminal <- [
          "event: response.completed\ndata: {\n\n",
          "data: {\nevent: response.failed\n\n",
          "event: response.incomplete\ndata: []\n\n"
        ],
        parse <- [&ResponseUsage.from_sse/1, &ResponseUsage.from_websocket_body/1] do
      assert %{status: "usage_unknown"} = parse.(progress <> terminal)
    end
  end

  # findings#245. The catalog's own name for the priority tier is `fast`, and
  # matching the raw value dropped it -- which then priced a priority response
  # at standard rates, because an absent reported tier falls back to the
  # request. Canonicalizing before bounding is what keeps it.
  test "a reported tier is canonicalized before it is bounded, on both transports" do
    for {reported, expected} <- [
          {"fast", "priority"},
          {" PRIORITY ", "priority"},
          {"Default", "default"},
          {"priority", "priority"},
          {"turbocharged", nil},
          {String.duplicate("x", 70), nil}
        ] do
      streamed =
        ResponseUsage.from_stream_event(%{"service_tier" => reported, "usage" => @usage})

      assert streamed.service_tier == expected,
             "streamed #{inspect(reported)} became #{inspect(streamed.service_tier)}"

      for parse <- [&ResponseUsage.from_sse/1, &ResponseUsage.from_websocket_body/1] do
        parsed = parse.(sse(%{"service_tier" => reported, "usage" => @usage}))

        assert parsed.service_tier == expected,
               "non-streamed #{inspect(reported)} became #{inspect(parsed.service_tier)}"
      end
    end
  end

  test "stream tier metadata is bounded and does not retain the decoded frame" do
    for tier <- ["priority", String.duplicate("x", 70), String.duplicate("x", 140_000)] do
      decoded =
        CodexPooler.JSON.decode!(
          CodexPooler.JSON.encode!(%{
            "usage" => Map.put(@usage, "attribution", String.duplicate("x", 200_000)),
            "service_tier" => tier
          })
        )

      assert %{status: "usage_known", total_tokens: 12} =
               usage =
               ResponseUsage.from_stream_event(decoded)

      if tier == "priority" do
        assert usage.service_tier == "priority"
        assert :binary.referenced_byte_size(usage.service_tier) <= 80
      else
        assert usage.service_tier == nil
      end

      assert byte_size(:erlang.term_to_binary(usage)) < 512
    end
  end

  defp sse(event), do: "data: " <> CodexPooler.JSON.encode!(event) <> "\n\n"
end
