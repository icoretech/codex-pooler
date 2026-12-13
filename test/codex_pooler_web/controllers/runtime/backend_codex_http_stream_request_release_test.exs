defmodule CodexPoolerWeb.Runtime.BackendCodexHttpStreamRequestReleaseTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport, only: [gateway_setup: 2, register_unboxed_pool_cleanup!: 1, start_public_endpoint!: 0, start_upstream: 1]

  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.Transports.Streaming.StreamRelay
  alias CodexPooler.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag capture_log: true
  @budget 30_000
  @body_bytes 6 * 1024 * 1024
  @requests 2

  # The connection process reads, decodes, digests and re-encodes the request
  # and then only relays the response, so whatever it still references of the
  # request at that point stays allocated for the whole stream; a few large
  # requests streaming at once were enough to exhaust a replica. The bound is
  # the decoded request, which the finalizer and a first-event retry still
  # read: a retained body, read chunk or serialization would exceed it. No
  # timing and no memory sampling: the upstream holds every stream open, and
  # each process reports the binaries it references.
  @tag slow: "real native HTTP requests carry 6 MiB of history each"
  test "a streaming native HTTP request keeps no more than its decoded request in the connection process", context do
    CodexPooler.DataCase.stop_sandbox(context.sandbox_owner, context.sandbox_settings_cache)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    :ok = Sandbox.mode(Repo, :auto)
    CodexPooler.AccountsFixtures.committed_bootstrap_owner_fixture!()

    gate = make_ref()
    completed = %{"type" => "response.completed", "response" => %{"id" => "resp_synthetic_release", "status" => "completed", "usage" => %{"input_tokens" => 3, "output_tokens" => 1, "total_tokens" => 4}}}
    upstream = start_upstream(FakeUpstream.gated_terminal_sse_stream([], {"response.completed", completed}, notify: self(), release_ref: gate))
    fixture = gateway_setup(upstream, [])
    register_unboxed_pool_cleanup!(fixture)
    port = start_public_endpoint!()
    bodies = for n <- 1..@requests, do: body(fixture, n)
    before = MapSet.new(Process.list())

    clients =
      for {thread, body} <- bodies do
        Task.async(fn ->
          Req.post!("http://127.0.0.1:#{port}/backend-api/codex/responses", body: body, headers: [{"authorization", fixture.authorization}, {"content-type", "application/json"}, {"x-codex-window-id", "#{thread}:0"}], retry: false, receive_timeout: @budget).status
        end)
      end

    handlers =
      for _request <- bodies do
        assert_receive {:fake_upstream_gate, :before_terminal, handler, ^gate}, @budget
        handler
      end

    on_exit(fn -> Enum.each(handlers, &send(&1, {:fake_upstream_release_gate, gate})) end)

    # The upstream reaches its gate before the connection process receives the
    # response headers; the release happens before the relay's first receive.
    relays = await_relaying_processes(before, System.monotonic_time(:millisecond) + @budget)
    body_bytes = bodies |> Enum.map(&byte_size(elem(&1, 1))) |> Enum.min()

    # What is left is the decoded request the finalizer still reads, which is
    # smaller than the body it was decoded from.
    for relay <- relays, do: assert(exclusively_held_binary_bytes(relay) < body_bytes)

    Enum.each(handlers, &send(&1, {:fake_upstream_release_gate, gate}))
    assert Task.await_many(clients, @budget) == List.duplicate(200, @requests)
  end

  defp body(fixture, n) do
    thread = Ecto.UUID.generate()
    metadata = CodexPooler.JSON.encode!(%{"session_id" => thread, "thread_id" => thread, "turn_id" => "synthetic-release-#{n}", "request_kind" => "turn", "agent_name" => "synthetic-worker"})
    body = CodexPooler.JSON.encode!(%{"model" => fixture.model.exposed_model_id, "input" => input(), "stream" => true, "store" => false, "client_metadata" => %{"x-codex-turn-metadata" => metadata}})
    assert byte_size(body) > @body_bytes
    {thread, body}
  end

  # The mailbox history makes the request take every digest path before it
  # streams: the opening witness and the mailbox continuation witnesses.
  defp input do
    history = Enum.flat_map(1..800, fn n -> [%{"type" => "function_call", "id" => "fc_synthetic_#{n}", "call_id" => "synthetic-call-#{n}", "name" => "synthetic_tool", "arguments" => "{}"}, %{"type" => "function_call_output", "call_id" => "synthetic-call-#{n}", "output" => String.duplicate("synthetic tool output #{n}\n", div(@body_bytes, 800 * 24) + 1)}] end)
    mail = %{"type" => "agent_message", "author" => "synthetic-peer", "recipient" => "synthetic-worker", "content" => [%{"type" => "input_text", "text" => "synthetic mailbox delivery"}]}
    reasoning = %{"type" => "reasoning", "id" => "rs_synthetic", "summary" => [], "encrypted_content" => "synthetic-reasoning"}
    [%{"type" => "message", "role" => "user", "content" => [%{"type" => "input_text", "text" => "synthetic startup"}]} | history] ++ [reasoning, mail]
  end

  defp await_relaying_processes(before, deadline) do
    case relaying_processes(before) do
      relays when length(relays) == @requests ->
        relays

      _fewer ->
        assert System.monotonic_time(:millisecond) < deadline, "the connection processes never reached the stream relay"
        Process.sleep(10)
        await_relaying_processes(before, deadline)
    end
  end

  defp relaying_processes(before) do
    for pid <- Process.list(), not MapSet.member?(before, pid), {:current_stacktrace, stack} <- [Process.info(pid, :current_stacktrace)], Enum.any?(stack, &(elem(&1, 0) == StreamRelay)), do: pid
  end

  # The reference-counted binaries only this process keeps allocated: the
  # request body, the chunks it was read in and the serializations made of it.
  # The encoded upstream body is not among them, because the upstream request
  # in flight holds it for as long as the response streams.
  defp exclusively_held_binary_bytes(pid) do
    {:binary, binaries} = Process.info(pid, :binary)
    for({id, size, 1} <- binaries, uniq: true, do: {id, size}) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end
end
