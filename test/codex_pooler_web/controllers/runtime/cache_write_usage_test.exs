defmodule CodexPoolerWeb.Runtime.CacheWriteUsageTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport, only: [curl_json_request!: 4, gateway_setup: 1, native_text_input: 1, start_public_endpoint!: 0, start_upstream: 1]
  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport, only: [model_serving_scope: 0, set_model_serving_mode!: 3]

  alias CodexPooler.Accounting.{Attempt, LedgerEntry}
  alias CodexPooler.{Events, FakeUpstream, Repo}

  @moduletag capture_log: true
  @buckets %{"ttl_30m_tokens" => 12, "ttl_12h_tokens" => 8}

  # With 20 writes, 40 of the 100 input tokens are ordinary input and 40 are cached reads.
  # At the fixture's rates this costs 40*10 + 40*1 + 20*3 + 5*20 = 600 micros.
  for mode <- ~w(full lite),
      {shape, counters, writes, cost} <- [
        {:scalar, %{"input_tokens_details" => %{"cached_tokens" => 40, "cache_write_tokens" => 20}}, 20, 600},
        {:nested, %{"input_tokens_details" => %{"cached_tokens" => 40, "cache_write_tokens_details" => @buckets}}, 20, 600},
        {:top_level, %{"input_tokens_details" => %{"cached_tokens" => 40}, "cache_write_tokens_details" => @buckets}, 20, 600},
        {:scalar_zero, %{"input_tokens_details" => %{"cached_tokens" => 40, "cache_write_tokens" => 0}, "cache_write_tokens_details" => @buckets}, 0, 740}
      ] do
    @tag mode: mode, counters: counters, writes: writes, cost: cost
    test "#{mode} native SSE settles #{shape} cache writes as part of input", ctx do
      usage = Map.merge(ctx.counters, %{"input_tokens" => 100, "output_tokens" => 5, "total_tokens" => 105})
      terminal = %{"type" => "response.completed", "response" => %{"id" => "resp_cache_write", "status" => "completed", "output" => [], "usage" => usage}}
      frame = "event: response.completed\ndata: #{CodexPooler.JSON.encode!(terminal)}\n\n"
      upstream = start_upstream(FakeUpstream.sse_stream([frame]))
      setup = gateway_setup(upstream)
      set_model_serving_mode!(model_serving_scope(), setup, ctx.mode)
      setup.pricing |> Ecto.Changeset.change(cache_write_token_micros: Decimal.new(3)) |> Repo.update!()
      pool_id = setup.pool.id
      :ok = Events.subscribe_pool(pool_id, ["request_logs"])

      payload = %{"model" => setup.model.exposed_model_id, "input" => native_text_input("synthetic usage"), "stream" => true}
      {headers, body} = curl_json_request!(start_public_endpoint!(), setup.authorization, payload, "/backend-api/codex/responses")
      assert String.starts_with?(headers, "HTTP/1.1 200")
      assert body =~ frame

      assert_receive {Events, %{pool_id: ^pool_id, reason: "request_finalized", payload: %{"request_id" => request_id, "status" => "succeeded"}}}, 15_000
      settlement = Repo.get_by!(LedgerEntry, request_id: request_id, entry_kind: "settlement", amount_status: "recorded")
      attempt = Repo.get!(Attempt, settlement.attempt_id)
      assert attempt.transport == "http_sse"
      assert attempt.response_metadata["routing"]["model_serving_mode"] == ctx.mode
      assert settlement.usage_status == "usage_known"
      assert {settlement.input_tokens, settlement.cached_input_tokens, settlement.output_tokens, settlement.total_tokens} == {100, 40, 5, 105}
      assert settlement.cache_write_tokens == ctx.writes
      assert Decimal.equal?(settlement.settled_cost_micros, Decimal.new(ctx.cost))
    end
  end
end
