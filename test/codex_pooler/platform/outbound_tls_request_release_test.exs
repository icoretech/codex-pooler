defmodule CodexPooler.Platform.OutboundTLSRequestReleaseTest do
  # OTP gives every TLS connection a sender process. After a request it kept
  # references to the body and its encrypted records, about twice the body,
  # until something made it collect: a quiet connection never did, so a 71 MB
  # request pinned 145 MB for its whole response stream and while the
  # connection stayed pooled.
  #
  # Each test follows the one sender that belongs to its own client socket, and
  # never collects on its behalf: it waits for the sender to hibernate by itself
  # and reads what it still references. The sender is monitored, so a
  # dead one fails the test instead of passing as "holds nothing", and a second
  # large request must leave through the same sender.
  use CodexPooler.DataCase, async: false

  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.Transports.UpstreamConnectionProbe
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request
  alias CodexPooler.Platform.OutboundHTTP
  alias CodexPooler.ProviderCreditsDispatchSupport
  alias CodexPooler.TestAppEnv

  @moduletag capture_log: true
  @detection_timeout_ms 15_000
  @body_bytes 8_000_000
  @released_bytes 1_000_000

  setup do
    TestAppEnv.restore_on_exit(OutboundHTTP)
    Application.put_env(:codex_pooler, OutboundHTTP, proxy_config: %{http: [], https: [], no_proxy: []})
    san = {:Extension, {2, 5, 29, 17}, false, [{:iPAddress, <<127, 0, 0, 1>>}]}
    certificate = :public_key.pkix_test_data(%{root: [digest: :sha256, key: {:rsa, 2048, 65_537}], peer: [digest: :sha256, key: {:rsa, 2048, 65_537}, extensions: [san]]})
    trust_test_ca!(certificate[:cacerts])
    %{tls: [cert: certificate[:cert], key: certificate[:key]]}
  end

  @tag slow: "waits for two real TLS idle intervals on one streaming HTTP connection"
  test "an HTTP connection releases each large request while its response is still streaming", %{tls: tls} do
    gates = [make_ref(), make_ref()]
    completed = {"response.completed", %{"type" => "response.completed"}}
    parts = large_body_parts()

    # provenance: synthetic_adversarial
    {url, upstream} = start_tls_upstream!(FakeUpstream.strict_sequence(for(gate <- gates, do: FakeUpstream.gated_terminal_sse_stream([], completed, notify: self(), release_ref: gate))), tls)

    # Only the request that opened the connection owns its socket, so the sender
    # is found there. Bandit serves both HTTP/1 requests in the same handler.
    Enum.zip_reduce(gates, ["fresh", "reused"], {nil, nil}, fn gate, expected_connection, {sender, previous_handler} ->
      {result, connection} =
        UpstreamConnectionProbe.observe(fn probe -> OutboundHTTP.post(url, [body: parts, into: :self, retry: false, receive_timeout: 30_000] ++ probe) end)

      assert {:ok, %Req.Response{status: 200, body: %Req.Response.Async{ref: {_pool, connection_owner}} = body}} = result
      assert_receive {:fake_upstream_gate, :before_terminal, handler, ^gate}, @detection_timeout_ms
      release = fn -> send(handler, {:fake_upstream_release_gate, gate}) end
      on_exit(gate, release)

      sender =
        try do
          assert connection == expected_connection
          if previous_handler, do: assert(handler == previous_handler)
          sender = sender || connection_owner |> tls_connection_of() |> sender_of()
          assert_releases_request(sender)
          sender
        after
          release.()
          on_exit(gate, fn -> :ok end)
        end

      assert Enum.join(body) =~ "response.completed"
      {sender, handler}
    end)

    assert_received_both(upstream, IO.iodata_length(parts))
  end

  @tag slow: "waits for two real TLS idle intervals on one provider websocket"
  test "a provider websocket releases each large request while the connection stays open", %{tls: tls} do
    terminal = FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(%{"type" => "response.completed", "response" => %{"id" => "resp_synthetic_release", "status" => "completed"}})])
    request = FakeUpstream.expect_request(method: "WEBSOCKET", websocket_connection_ordinal: 1, json: [valid: true], respond: terminal)

    # provenance: synthetic_adversarial
    {url, upstream} = start_tls_upstream!(FakeUpstream.strict_sequence([request, request]), tls)
    session = start_supervised!({UpstreamWebsocketSession, []})

    request = %Request{
      provider_credits_context: ProviderCreditsDispatchSupport.context!(),
      url: url,
      headers: [],
      payload: IO.iodata_to_binary(large_body_parts()),
      timeouts: %{connect_timeout_ms: 5_000, receive_timeout_ms: 15_000},
      writer: fn _text -> :ok end
    }

    senders =
      for _request <- 1..2 do
        assert {:ok, %{terminal: "response.completed"}} = UpstreamWebsocketSession.request(session, request)
        {:sslsocket, _handle, _connection, sender, _transport, _callback, _table, _config} = Mint.HTTP.get_socket(:sys.get_state(session).conn)
        assert_releases_request(sender)
        sender
      end

    assert [sender, sender] = senders
    assert_received_both(upstream, byte_size(request.payload))
  end

  test "a redirect from a TLS target to a plain one drops the option and connects", %{tls: tls} do
    {:ok, plain} = FakeUpstream.start_link(FakeUpstream.json_response(%{"synthetic" => "plain"}))
    on_exit(fn -> FakeUpstream.stop(plain) end)
    redirect = FakeUpstream.json_response_with_headers(%{}, [{"location", FakeUpstream.url(plain) <> "/plain"}], 302)

    # provenance: synthetic_adversarial
    {url, _upstream} = start_tls_upstream!(redirect, tls)

    assert {:ok, %Req.Response{status: 200, body: %{"synthetic" => "plain"}}} = OutboundHTTP.get(url, retry: false)
  end

  test "only TLS targets carry the option, across a scheme change" do
    secure = OutboundHTTP.pool_options_for_url("https://upstream.invalid/", transport_opts: [timeout: 10])
    assert secure[:conn_opts][:transport_opts] == [timeout: 10, hibernate_after: 1_000]

    assert OutboundHTTP.pool_options_for_url("http://upstream.invalid/", secure[:conn_opts])[:conn_opts] == [transport_opts: [timeout: 10]]
    assert OutboundHTTP.pool_options_for_url("https://upstream.invalid/", secure[:conn_opts])[:conn_opts] == secure[:conn_opts]
    refute Keyword.has_key?(OutboundHTTP.pool_options_for_url("http://upstream.invalid/"), :conn_opts)
  end

  defp start_tls_upstream!(mode, tls) do
    {:ok, upstream} = FakeUpstream.start_link(mode, scheme: :https, thousand_island_options: [transport_options: tls])
    on_exit(fn -> FakeUpstream.stop(upstream) end)
    {"https://127.0.0.1:#{URI.parse(FakeUpstream.url(upstream)).port}/backend-api/codex/responses", upstream}
  end

  defp assert_received_both(upstream, expected_bytes) do
    :ok = FakeUpstream.verify!(upstream)
    assert expected_bytes >= @body_bytes
    sizes = Enum.map(FakeUpstream.requests(upstream), &byte_size(&1.body))
    assert sizes == [expected_bytes, expected_bytes]
  end

  # In parts, the way a large native request reaches Finch.
  defp large_body_parts, do: [~s({"type":"response.create","input":["), :binary.copy("a", div(@body_bytes, 2)), ~s(",") | [:binary.copy("b", div(@body_bytes, 2)), ~s("]})]]

  # A TLS connection process monitors the process that owns its socket.
  defp tls_connection_of(owner) do
    {:monitored_by, monitors} = Process.info(owner, :monitored_by)
    assert [connection] = Enum.filter(monitors, &(is_pid(&1) and initial_call(&1) == {:ssl_gen_statem, :init, 1}))
    connection
  end

  # The connection and its sender are the two children of one supervisor.
  defp sender_of(connection) do
    {:dictionary, dictionary} = Process.info(connection, :dictionary)
    children = dictionary |> Keyword.fetch!(:"$ancestors") |> hd() |> Supervisor.which_children()
    assert [sender] = for({_id, pid, _type, _modules} <- children, initial_call(pid) == {:tls_sender, :init, 1}, do: pid)
    sender
  end

  defp initial_call(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> dictionary[:"$initial_call"]
      nil -> nil
    end
  end

  # The sender can already have hibernated when the peer finishes reading.
  # Arm the trace before measuring so we cannot miss a pending hibernation.
  defp assert_releases_request(sender) do
    assert initial_call(sender) == {:tls_sender, :init, 1}
    monitor = Process.monitor(sender)
    trace = :trace.session_create(__MODULE__, self(), [])

    try do
      1 = :trace.process(trace, sender, true, [:running])
      held = referenced_bytes(sender)

      if held >= @released_bytes do
        receive do
          {:trace, ^sender, :out, {:gen_statem, :loop_hibernate, 3}} -> :ok
          {:DOWN, ^monitor, :process, ^sender, reason} -> flunk("the TLS sender stopped: #{inspect(reason)}")
        after
          @detection_timeout_ms -> flunk("the TLS sender still references #{held} bytes after a #{@body_bytes}-byte request")
        end
      end

      assert referenced_bytes(sender) < @released_bytes
    after
      :trace.session_destroy(trace)
      Process.demonitor(monitor, [:flush])
      flush_trace(sender, :erlang.trace_delivered(sender))
    end
  end

  # The next request on this connection must not see the events of this one.
  defp flush_trace(sender, delivered) do
    receive do
      {:trace, ^sender, _event, _info} -> flush_trace(sender, delivered)
      {:trace_delivered, ^sender, ^delivered} -> :ok
    after
      @detection_timeout_ms -> flunk("the TLS sender trace did not finish")
    end
  end

  defp referenced_bytes(pid) do
    assert {:binary, references} = Process.info(pid, :binary)
    references |> Enum.uniq_by(&elem(&1, 0)) |> Enum.sum_by(&elem(&1, 1))
  end

  defp trust_test_ca!(certificates) do
    previous = :persistent_term.get(:pubkey_os_cacerts, :absent)
    path = Path.join(System.tmp_dir!(), "tls-request-release-#{Ecto.UUID.generate()}.pem")

    on_exit(fn ->
      if previous == :absent, do: :public_key.cacerts_clear(), else: :persistent_term.put(:pubkey_os_cacerts, previous)
      File.rm!(path)
    end)

    File.write!(path, :public_key.pem_encode(Enum.map(certificates, &{:Certificate, &1, :not_encrypted})))
    :ok = :public_key.cacerts_load(String.to_charlist(path))
  end
end
