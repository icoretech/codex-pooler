defmodule CodexPoolerWeb.Runtime.BackendCodexSearchTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import CodexPooler.PoolerFixtures, only: [active_api_key_fixture: 1]
  import CodexPoolerWeb.Runtime.BackendCodexTestSupport
  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport, only: [model_serving_scope: 0, set_model_serving_mode!: 3]

  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request}
  alias CodexPooler.{FakeUpstream, Repo}
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Gateway.Persistence.{BridgeAffinity, CodexSession}

  @path "/backend-api/codex/alpha/search"
  @reply %{"output" => "synthetic result turn0search0", "encrypted_output" => "synthetic-opaque-search-output", "results" => [%{"type" => "synthetic_result", "extra" => %{"a" => 1}}]}

  for mode <- ["full", "lite"] do
    @mode mode
    test "standalone search carries the native envelope on #{mode} without a Responses conversion" do
      upstream = start_upstream(FakeUpstream.json_response(@reply))
      setup = gateway_setup(upstream)
      set_model_serving_mode!(model_serving_scope(), setup, @mode)
      body = search(setup)

      response = post_search(setup, body)
      assert json_response(response, 200) == @reply
      assert [sent] = FakeUpstream.requests(upstream)
      assert {sent.method, sent.path} == {"POST", @path}
      assert {:ok, _scoped_id} = Ecto.UUID.cast(sent.json["id"])
      refute sent.json["id"] == body["id"]
      assert Map.delete(sent.json, "id") == %{Map.delete(body, "id") | "model" => setup.model.upstream_model_id}

      assert [request] = Repo.all(from r in Request, where: r.pool_id == ^setup.pool.id)
      assert request.status == "succeeded"
      assert request.endpoint == @path
      assert request.transport == "http_json"
      assert request.api_key_id == setup.api_key.id
      assert request.requested_model == setup.model.exposed_model_id
      assert request.usage_status == "usage_unknown"
      assert [attempt] = Repo.all(from a in Attempt, where: a.request_id == ^request.id)
      assert attempt.response_metadata["routing"]["model_serving_mode"] == @mode
      ledger = Repo.all(from l in LedgerEntry, where: l.request_id == ^request.id)
      metadata = :erlang.term_to_binary({request, attempt, ledger, Repo.all(BridgeAffinity)})

      for value <- [body["id"], sent.json["id"], "synthetic search input", "synthetic search query", @reply["output"], @reply["encrypted_output"], "synthetic_result"] do
        assert :binary.match(metadata, value) == :nomatch
      end
    end
  end

  test "search IDs bind follow-up references to one key and one search session" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    other = active_api_key_fixture(setup.pool)
    body = search(setup)
    followup = %{body | "commands" => %{"open" => [%{"ref_id" => "turn0search0"}]}}

    for {key, query} <- [{setup, body}, {setup, followup}, {other, body}, {setup, search(setup)}] do
      assert json_response(post_search(key, query), 200) == @reply
    end

    [first, second, sibling, different] = FakeUpstream.requests(upstream)
    assert first.json["id"] == second.json["id"]
    assert second.json["commands"] == followup["commands"]
    refute first.json["id"] == sibling.json["id"]
    refute first.json["id"] == different.json["id"]
    assert Repo.aggregate(CodexSession, :count) == 0
  end

  test "search statements, locations and input details stay out of gateway debug output" do
    previous = CodexPooler.TestAppEnv.restore_on_exit(OperationalSettings)
    Application.put_env(:codex_pooler, OperationalSettings, previous |> Keyword.put(:settings, %OperationalSettings{gateway_debug?: true}) |> Keyword.put(:use_instance_settings?, false))
    assert OperationalSettings.current().gateway_debug?
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    body = search(setup)
    body = put_in(body, ["settings", "user_location"], %{"type" => "approximate", "city" => "synthetic-location"})
    {response, logs} = ExUnit.CaptureLog.with_log(fn -> post_search(setup, body) end)
    assert json_response(response, 200) == @reply
    refute logs =~ "gateway_debug payload"
    assert [attempt] = Repo.all(Attempt)
    refute Map.has_key?(attempt.response_metadata, "gateway_debug")

    for text <- [body["id"], "synthetic-location", "synthetic search input", "synthetic search query", @reply["output"]] do
      refute logs =~ text
      refute Jason.encode!(attempt.response_metadata) =~ text
    end
  end

  test "a second lookup follows the eligible upstream even when the rotation strategy would move it" do
    servers = for _ <- 1..2, do: start_upstream(FakeUpstream.json_response(@reply))
    [a, b] = servers
    setup = gateway_setup(a)
    other = gateway_upstream(setup.pool, b, "synthetic-second-upstream", compact?: false)
    prime_routing_quota!(other.identity)
    put_model_source_assignments!(setup.model, [setup.assignment, other.assignment])
    use_routing_strategy!(setup.pool, "least_recent_success", 2)

    body = search(setup)
    followup = %{body | "commands" => %{"open" => [%{"ref_id" => "turn0search0"}]}}
    assert json_response(post_search(setup, body), 200) == @reply
    assert json_response(post_search(setup, followup), 200) == @reply
    assert Enum.sort(Enum.map(servers, &FakeUpstream.count/1)) == [0, 2]
    assert [%BridgeAffinity{affinity_kind: "search_session"}] = Repo.all(BridgeAffinity)

    assert json_response(post_search(setup, search(setup)), 200) == @reply
    assert Enum.sort(Enum.map(servers, &FakeUpstream.count/1)) == [1, 2]
  end

  test "only bounded turn metadata is forwarded and a Responses turn is never claimed" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    metadata = Jason.encode!(%{"request_kind" => "turn"})

    response =
      build_conn()
      |> auth(setup)
      |> put_req_header("session-id", "synthetic-responses-session")
      |> put_req_header("x-codex-turn-state", "synthetic-responses-state")
      |> put_req_header("x-codex-previous-response-id", "resp_synthetic_prior")
      |> put_req_header("x-codex-turn-metadata", metadata)
      |> put_req_header("x-openai-subagent", "synthetic-subagent")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("content-encoding", "gzip")
      |> post(@path, :zlib.gzip(Jason.encode!(search(setup))))

    assert json_response(response, 200) == @reply
    assert [sent] = FakeUpstream.requests(upstream)
    headers = Map.new(sent.headers)
    assert headers["x-codex-turn-metadata"] == metadata
    refute headers["authorization"] == setup.authorization

    for name <- ~w(session-id x-codex-turn-state x-codex-previous-response-id x-openai-subagent x-openai-internal-codex-responses-lite) do
      refute Map.has_key?(headers, name)
    end

    assert Repo.aggregate(CodexSession, :count) == 0
  end

  test "search honors the key's model policy before dispatch" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    setup.api_key |> Ecto.Changeset.change(allowed_model_identifiers: ["another-model"]) |> Repo.update!()
    assert %{"error" => %{"code" => "model_not_allowed"}} = json_response(post_search(setup, search(setup)), 400)
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(LedgerEntry, :count) == 0
  end

  test "an enforced tier is not injected into search and an enforced reasoning effort is retained" do
    upstream = start_upstream(FakeUpstream.json_response(%{"output" => "ok"}))
    setup = gateway_setup(upstream, model_metadata: %{"service_tiers" => [%{"id" => "priority", "name" => "Priority"}]})
    setup.api_key |> Ecto.Changeset.change(enforced_service_tier: "priority", enforced_reasoning_effort: "high") |> Repo.update!()
    assert json_response(post_search(setup, search(setup)), 200) == %{"output" => "ok"}
    assert [sent] = FakeUpstream.requests(upstream)
    refute Map.has_key?(sent.json, "service_tier")
    assert sent.json["reasoning"]["effort"] == "high"
  end

  test "search still requires an eligible backend for an enforced tier" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    setup.api_key |> Ecto.Changeset.change(enforced_service_tier: "priority") |> Repo.update!()
    assert %{"error" => %{"code" => "no_compatible_backend"}} = json_response(post_search(setup, search(setup)), 503)
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "the search session never overrides an exhausted account" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    body = search(setup)
    assert json_response(post_search(setup, body), 200) == @reply
    prime_exhausted_routing_quota!(setup.identity)
    refused = post_search(setup, body)
    assert refused.status == 429
    assert FakeUpstream.count(upstream) == 1
    assert Repo.aggregate(Attempt, :count) == 1
  end

  for status <- [400, 404, 422, 429] do
    @status status
    test "provider HTTP #{status} preserves status and hides upstream prose" do
      private = "synthetic backend detail"
      upstream = start_upstream(FakeUpstream.json_response(%{"error" => %{"code" => "invalid_parameter", "message" => private}}, @status))
      setup = gateway_setup(upstream)
      response = post_search(setup, search(setup))
      assert %{"error" => %{"message" => _message}} = json_response(response, @status)
      refute response.resp_body =~ private
      assert [%Request{status: "failed"} = request] = Repo.all(Request)
      assert [%Attempt{upstream_status_code: @status} = attempt] = Repo.all(Attempt)
      assert :binary.match(:erlang.term_to_binary({request, attempt}), private) == :nomatch
    end
  end

  test "malformed and streaming search bodies never cause a reservation" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)

    for {key, value} <- [
          {"model", false},
          {"id", nil},
          {"id", "   "},
          {"id", String.duplicate("x", 513)},
          {"commands", []},
          {"input", [false]},
          {"max_output_tokens", -1},
          {"settings", 4},
          {"reasoning", "high"},
          {"stream", true},
          {"previous_response_id", "resp_sample"},
          {"service_tier", "priority"},
          {"tools", []}
        ] do
      body = Map.put(search(setup), key, value)
      assert %{"error" => %{"code" => code}} = json_response(post_search(setup, body), 400)
      assert code in ["invalid_request", "unsupported_parameter"]
    end

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(BridgeAffinity, :count) == 0
  end

  test "an invalid provider result fails before success or search affinity is recorded" do
    upstream = start_upstream(FakeUpstream.json_response(%{"output" => [], "results" => []}))
    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, setup.assignment) |> Ecto.Changeset.change(route_class: "proxy_http") |> Repo.update!()
    assert %{"error" => %{"code" => "invalid_upstream_response"}} = json_response(post_search(setup, search(setup)), 502)
    assert [%Request{status: "failed"}] = Repo.all(Request)
    assert [%Attempt{status: "failed", upstream_status_code: 200}] = Repo.all(Attempt)
    assert Repo.aggregate(BridgeAffinity, :count) == 0
    assert %{status: "half_open", probe_admission_ids: [], success_count: 0, metadata: %{"probe_in_flight_count" => 0}} = Repo.reload!(circuit)
  end

  test "authentication precedes parsing, malformed requests cannot reach an upstream" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    invalid = build_conn() |> put_req_header("content-type", "application/json") |> post(@path, "{")
    assert invalid.status == 401
    assert (build_conn() |> auth(setup) |> put_req_header("content-type", "application/json") |> post(@path, "{")).status == 400
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
  end

  test "standalone search rejects form and multipart bodies after auth and before parsing" do
    upstream = start_upstream(FakeUpstream.json_response(@reply))
    setup = gateway_setup(upstream)
    form = URI.encode_query(%{"id" => Ecto.UUID.generate(), "model" => setup.model.exposed_model_id})

    for {type, body} <- [{"application/x-www-form-urlencoded", form}, {"multipart/form-data", "malformed multipart"}, {"text/plain", form}] do
      anonymous = build_conn() |> put_req_header("content-type", type) |> post(@path, body)
      assert json_response(anonymous, 401)["error"]["code"] == "api_key_missing"
      rejected = build_conn() |> auth(setup) |> put_req_header("content-type", type) |> post(@path, body)
      assert json_response(rejected, 415)["error"]["code"] == "unsupported_media_type"
    end

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
  end

  defp post_search(key, body) do
    build_conn() |> auth(key) |> put_req_header("content-type", "application/json") |> post(@path, Jason.encode!(body))
  end

  defp search(setup) do
    %{
      "id" => Ecto.UUID.generate(),
      "model" => setup.model.exposed_model_id,
      "commands" => %{"search_query" => [%{"q" => "synthetic search query"}]},
      "settings" => %{"allowed_callers" => ["direct"], "external_web_access" => true},
      "input" => [%{"role" => "user", "type" => "message", "content" => [%{"type" => "input_text", "text" => "synthetic search input"}]}],
      "max_output_tokens" => 10_000
    }
  end
end
