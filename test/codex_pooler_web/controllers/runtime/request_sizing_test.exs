defmodule CodexPoolerWeb.Runtime.RequestSizingTest do
  # Not async: one test traces a function of the shared JSON module.
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport, only: [auth: 2, gateway_setup: 1, gateway_setup: 2, start_upstream: 1]

  alias CodexPooler.Accounting.PricingResolution.Costing
  alias CodexPooler.Accounting.Request
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway
  alias CodexPooler.Repo

  @responses_endpoint "/backend-api/codex/responses"

  test "a native request is sized with one encoding and keeps its exact size and estimate", %{conn: conn} do
    setup = gateway_setup(start_upstream(completed_stream()))
    payload = %{"model" => setup.model.exposed_model_id, "stream" => true, "input" => [%{"type" => "message", "role" => "user", "content" => [%{"type" => "input_text", "text" => "h\u00E9 \"quoted\"\n"}]}]}
    conn = conn |> auth(setup) |> put_req_header("content-type", "application/json")

    {response, sizings} = count_input_sizings(fn -> post(conn, @responses_endpoint, CodexPooler.JSON.encode!(payload)) end)

    assert response.status == 200
    assert sizings == 1
    assert %{"request_bytes" => bytes, "reservation_snapshot_inputs" => %{"estimated_input_tokens" => tokens}} = recorded_metadata()
    assert bytes == encoded_size(payload)
    assert tokens == Costing.estimate_input_tokens(payload, %{source_endpoint: @responses_endpoint})
  end

  test "a native image edit records the size of the request with its images", %{conn: conn} do
    image = Base.decode64!("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => [%{"b64_json" => Base.encode64(image)}], "usage" => %{"input_tokens" => 7, "output_tokens" => 13, "total_tokens" => 20}}))
    source = image <> :binary.copy("x", 30_000)

    response = conn |> auth(gateway_setup(upstream)) |> post("/v1/images/edits", %{"model" => "gpt-image-2", "prompt" => "synthetic image", "image" => upload("source.png", "image/png", source)})

    assert response.status == 200
    assert recorded_metadata()["request_bytes"] > byte_size(source)
  end

  test "a transcription records the size of its payload apart from the size of its upload", %{conn: conn} do
    model = Gateway.backend_transcription_model()
    upstream = start_upstream(FakeUpstream.json_response(%{"text" => "synthetic transcript"}))
    setup = gateway_setup(upstream, exposed_model_id: model, upstream_model_id: "provider-transcribe", model_metadata: %{"input_modalities" => ["audio"], "modes" => ["transcription"]})

    response = conn |> auth(setup) |> post("/backend-api/transcribe", %{"file" => upload("source.wav", "audio/wav", :binary.copy("a", 9_000))})

    assert response.status == 200
    payload = %{"model" => model, "file" => %{"kind" => "upload", "bytes" => 9_000}}
    assert %{"upload_bytes" => 9_000, "request_bytes" => bytes, "reservation_snapshot_inputs" => %{"estimated_input_tokens" => tokens}} = recorded_metadata()
    assert bytes == encoded_size(payload)
    assert tokens == Costing.estimate_input_tokens(payload)
  end

  test "a standalone search records the size of the request with its rewritten session id", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"output" => "synthetic output", "encrypted_output" => "synthetic", "results" => []}))
    setup = gateway_setup(upstream)
    payload = %{"id" => "short", "model" => setup.model.exposed_model_id, "commands" => %{"search_query" => [%{"q" => "synthetic"}]}, "settings" => %{}}

    response = conn |> auth(setup) |> put_req_header("content-type", "application/json") |> post("/backend-api/codex/alpha/search", CodexPooler.JSON.encode!(payload))

    assert response.status == 200
    assert [%{json: %{"id" => id}}] = FakeUpstream.requests(upstream)
    assert byte_size(id) != byte_size(payload["id"])
    assert recorded_metadata()["request_bytes"] == encoded_size(%{payload | "id" => id})
  end

  # A trace session of its own leaves the traces of other tests and of the
  # suite's guards alone. The request runs in a task because a tracer cannot
  # trace itself.
  defp count_input_sizings(request) do
    session = :trace.session_create(:request_sizing, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)

    task =
      Task.async(fn ->
        receive do
          :traced -> request.()
        end
      end)

    :trace.process(session, task.pid, true, [:call, :set_on_spawn])
    :trace.function(session, {CodexPooler.JSON, :encoded_byte_size!, 1}, [{[:"$1"], [{:is_map_key, "input", :"$1"}], [{:message, :input_sizing}]}], [:local])
    send(task.pid, :traced)
    response = Task.await(task, 15_000)
    delivered = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^delivered}

    {response, count_sizing_messages(0)}
  end

  defp count_sizing_messages(count) do
    receive do
      {:trace, _pid, :call, _mfa, :input_sizing} -> count_sizing_messages(count + 1)
    after
      0 -> count
    end
  end

  defp completed_stream do
    FakeUpstream.sse_stream([%{"type" => "response.completed", "response" => %{"id" => "resp_synthetic", "object" => "response", "status" => "completed", "output" => [], "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}}}])
  end

  defp upload(filename, content_type, bytes) do
    path = Path.join(System.tmp_dir!(), "request-sizing-#{System.unique_integer([:positive])}-#{filename}")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    %Plug.Upload{path: path, filename: filename, content_type: content_type}
  end

  defp recorded_metadata do
    assert [request] = Repo.all(Request)
    assert request.status == "succeeded"
    request.request_metadata
  end

  defp encoded_size(payload), do: byte_size(CodexPooler.JSON.encode!(payload))
end
