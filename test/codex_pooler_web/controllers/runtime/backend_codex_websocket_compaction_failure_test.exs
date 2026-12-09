defmodule CodexPoolerWeb.Runtime.BackendCodexWebsocketCompactionFailureTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import CodexPoolerWeb.Runtime.BackendCodexTestSupport
  import CodexPoolerWeb.Runtime.BackendCodexWebsocketOwnerForwardingSupport, only: [await_forwarding_persistence!: 3]

  alias CodexPooler.Access
  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request, RequestClientRetryLink}
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.Payloads.NativeCodexTurnMetadata
  alias CodexPooler.Gateway.Payloads.RequestOptions

  alias CodexPooler.Gateway.Persistence.{
    BridgeDemotion,
    CodexTurn,
    RoutingCircuitState
  }

  alias CodexPooler.Gateway.Runtime.Service
  alias CodexPooler.Gateway.Transports.Streaming.WebsocketCodec
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession
  alias CodexPooler.Gateway.Websocket
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams

  @raw_sentinel "synthetic-v2-terminal-private-message"
  @detection_timeout_ms 15_000

  test "V2 native collector preserves valid identifiers and omits malformed optionals" do
    cases = [
      {%{
         "type" => "compaction",
         "encrypted_content" => "synthetic-native-encrypted",
         "id" => "cmp_valid_native_id",
         "internal_chat_message_metadata_passthrough" => %{
           "turn_id" => "turn_valid_native_id",
           "ignored" => @raw_sentinel
         },
         "summary" => @raw_sentinel
       },
       %{
         "type" => "compaction",
         "encrypted_content" => "synthetic-native-encrypted",
         "id" => "cmp_valid_native_id",
         "internal_chat_message_metadata_passthrough" => %{
           "turn_id" => "turn_valid_native_id"
         }
       }},
      {%{
         "type" => "compaction",
         "encrypted_content" => "synthetic-native-encrypted",
         "id" => ["malformed-optional-id"],
         "internal_chat_message_metadata_passthrough" => %{
           "turn_id" => ["malformed-optional-turn-id"]
         }
       }, %{"type" => "compaction", "encrypted_content" => "synthetic-native-encrypted"}}
    ]

    for {source_item, expected_item} <- cases do
      mode =
        FakeUpstream.sse_stream([
          native_compaction_item_event(source_item),
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{"id" => "resp_native_success", "status" => "completed"}
           }}
        ])

      upstream = start_upstream(mode)
      setup = gateway_setup(upstream, compact?: true)
      {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
      {:ok, session} = Websocket.start_codex_session(auth, %{})

      assert :ok =
               Service.execute_websocket_response(
                 auth,
                 compact_payload(setup),
                 native_options(session, compact_payload(setup)),
                 fn frame -> send(self(), {:native_frame, frame}) end
               )

      assert_receive {:native_frame, done_frame}, 15_000
      assert_receive {:native_frame, completed_frame}, 15_000

      assert %{"type" => "response.output_item.done", "item" => ^expected_item} =
               CodexPooler.JSON.decode!(done_frame)

      assert %{
               "type" => "response.completed",
               "response" => %{"output" => [^expected_item]}
             } = CodexPooler.JSON.decode!(completed_frame)

      refute done_frame =~ @raw_sentinel
      refute completed_frame =~ @raw_sentinel
    end
  end

  for family <- [:failed, :failure_coded_incomplete, :top_level_error, :ordinary_incomplete, :session_budget] do
    @tag collector_family: family
    test "V2 native collector #{family} fails once without retry or replay", %{collector_family: family} do
      {event_type, terminal, {code, param}, diagnostics} = collector_terminal(family)

      mode =
        FakeUpstream.sse_stream(
          [native_compaction_item_event(), {event_type, terminal}],
          done: false
        )

      result = execute_failure(mode)

      assert result.error == nil
      assert_provider_failure_frame(result, diagnostics |> elem(1), code, param)

      assert_failure_contract(result, code,
        diagnostics: diagnostics,
        health: :neutral
      )
    end
  end

  for code <- ~w(inference_hook_denied content_policy_violation invalid_access_program unsupported_access_program access_program_not_enabled), type <- ["error", "response.failed"] do
    test "V2 collector #{type} #{code} is final and health-neutral" do
      code = unquote(code)
      type = unquote(type)
      error = %{"code" => code, "message" => @raw_sentinel}
      terminal = if type == "error", do: %{"type" => type, "error" => error}, else: %{"type" => type, "response" => %{"status" => "failed", "error" => error}}
      result = execute_failure(FakeUpstream.sse_stream([native_compaction_item_event(), {type, terminal}], done: false))
      assert result.error == nil
      assert_provider_failure_frame(result, "response.failed", code, nil)
      assert_failure_contract(result, code, diagnostics: {code, "response.failed", nil}, health: :neutral)
    end
  end

  defp collector_terminal(:failed), do: {"response.failed", response_failed(), {"context_length_exceeded", "input"}, {"context_length_exceeded", "response.failed", "input"}}
  defp collector_terminal(:failure_coded_incomplete), do: {"response.incomplete", failure_coded_incomplete(), {"server_error", "input"}, {"server_error", "response.failed", "input"}}
  defp collector_terminal(:top_level_error), do: {"error", top_level_error(), {"invalid_request", "input"}, {"invalid_request", "response.failed", "input"}}
  defp collector_terminal(:ordinary_incomplete), do: {"response.incomplete", ordinary_incomplete(), {"max_output_tokens", nil}, {"max_output_tokens", "response.incomplete", nil}}
  defp collector_terminal(:session_budget), do: {"response.failed", %{"type" => "response.failed", "response" => %{"status" => "failed", "error" => %{"code" => "budget_reached", "message" => @raw_sentinel}}}, {"budget_reached", nil}, {"budget_reached", "response.failed", nil}}

  test "V2 full-history collector preserves a canonicalized typeless terminal failure" do
    result =
      execute_failure(FakeUpstream.sse_stream([%{"detail" => @raw_sentinel}], done: false))

    assert result.error == nil
    assert_provider_failure_frame(result, "response.failed", "upstream_terminal_failure", nil)

    assert_failure_contract(result, "upstream_terminal_failure",
      diagnostics: {"upstream_terminal_failure", "response.failed", nil},
      health: :failed
    )
  end

  test "V2 full-history collector bounds malformed provider terminal diagnostics" do
    source_code = "bad " <> String.duplicate("private-terminal-", 20)

    terminal =
      response_failed()
      |> put_in(["response", "error", "code"], source_code)
      |> put_in(["response", "error", "param"], @raw_sentinel)

    result =
      execute_failure(
        FakeUpstream.sse_stream(
          [native_compaction_item_event(), {"response.failed", terminal}],
          done: false
        )
      )

    attempt =
      Repo.get_by!(Attempt, pool_upstream_assignment_id: result.selected_assignment.id)

    assert "sha256_" <> digest = attempt.response_metadata["upstream_error_code"]
    assert byte_size(digest) == 12
    assert attempt.response_metadata["stream_terminal_type"] == "response.failed"

    # A provider terminal is recorded through the provider diagnostics, not as a
    # collector rejection reason.
    refute Map.has_key?(attempt.response_metadata, "compaction_invalid_reason")

    refute inspect({result, attempt}) =~ source_code
    refute inspect({result, attempt}) =~ @raw_sentinel
  end

  test "V2 malformed native result fails once without retry or replay" do
    mode =
      FakeUpstream.sse_stream([
        {"response.output_item.done",
         %{
           "type" => "response.output_item.done",
           "item" => %{"type" => "compaction", "encrypted_content" => "   "}
         }},
        {"response.completed",
         %{
           "type" => "response.completed",
           "response" => %{"id" => "resp_malformed_compaction", "status" => "completed"}
         }}
      ])

    result = execute_failure(mode)

    assert result.error.code == "invalid_compaction_response"

    assert_failure_contract(result, "invalid_compaction_response",
      diagnostics: {nil, nil, nil},
      health: :failed
    )

    attempt = Repo.get_by!(Attempt, pool_upstream_assignment_id: result.selected_assignment.id)
    assert attempt.response_metadata["compaction_invalid_reason"] == "invalid_compaction"
  end

  test "V2 plain pre-terminal interruption stays health-neutral and never retries" do
    result = execute_failure(FakeUpstream.websocket_sse_then_close([]))

    assert result.error.code == "invalid_compaction_response"

    assert_failure_contract(result, "upstream_stream_error",
      diagnostics: {nil, nil, nil},
      health: :neutral
    )

    assert_transport_failure(result, "peer_close_frame", "upstream_close")
  end

  test "V2 upstream idle timeout records its exact health failure and never retries" do
    release_ref = make_ref()

    result =
      execute_failure(
        FakeUpstream.websocket_idle_timeout(notify: self(), release_ref: release_ref),
        receive_timeout: 100
      )

    assert_receive {:fake_upstream_timeout_barrier, :websocket_idle, upstream_pid, ^release_ref},
                   @detection_timeout_ms

    send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

    assert result.error.code == "invalid_compaction_response"

    assert_failure_contract(result, "stream_idle_timeout",
      diagnostics: {nil, nil, nil},
      health: :failed
    )

    assert_transport_failure(result, "pooler_receive_timeout", "receive_timeout")
  end

  @tag :strict_fake_upstream
  test "connection-bound compact suppresses retryable first-event replay" do
    anchor = "resp_connection_bound_retry_anchor"

    first_upstream =
      start_upstream(
        # provenance: observed findings #116 (type error websocket_connection_limit_reached terminal); rest synthetic
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}],
            respond:
              FakeUpstream.websocket_text_frames([
                CodexPooler.JSON.encode!(%{
                  "type" => "response.completed",
                  "response" => %{"id" => anchor, "status" => "completed", "output" => []}
                })
              ])
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"previous_response_id" => anchor}
            ],
            respond:
              FakeUpstream.websocket_text_frames([
                CodexPooler.JSON.encode!(%{
                  "type" => "error",
                  "status" => 400,
                  "code" => "websocket_connection_limit_reached",
                  "param" => "reasoning.effort",
                  "message" => @raw_sentinel
                })
              ])
          )
        ])
      )

    setup = gateway_setup(first_upstream, compact?: true)

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok,
            %{
              codex_session: session,
              upstream_websocket_session: upstream_websocket_session
            }} = Websocket.prepare_websocket_session(auth)

    request_options =
      Websocket.websocket_response_options(
        %{request_id: "connection-bound-retry-policy"},
        session,
        upstream_websocket_session,
        true
      )

    assert :ok =
             Service.execute_websocket_response(
               auth,
               ordinary_payload(setup, anchor),
               request_options,
               fn _frame -> :ok end
             )

    result =
      Service.execute_websocket_response(
        auth,
        compact_payload(setup, anchor),
        request_options,
        fn frame -> send(self(), {:unexpected_native_frame, frame}) end
      )

    assert FakeUpstream.count(first_upstream) == 2
    assert FakeUpstream.http_request_count(first_upstream) == 0
    assert FakeUpstream.websocket_connection_count(first_upstream) == 1

    compact_request =
      Repo.one!(
        from(request in Request,
          where:
            request.pool_id == ^setup.pool.id and
              request.endpoint == "/backend-api/codex/responses/compact"
        )
      )

    assert compact_request.status == "failed"
    assert compact_request.retry_count == 0

    assert [compact_attempt] =
             Repo.all(from(attempt in Attempt, where: attempt.request_id == ^compact_request.id))

    assert compact_attempt.status == "failed"
    refute compact_attempt.retryable

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^compact_request.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 1

    assert {:error, %{code: "invalid_compaction_response"}} = result
    refute_received {:unexpected_native_frame, _frame}
    assert :ok = FakeUpstream.verify!(first_upstream)
  end

  for provider_code <- ["invalid_api_key", "server_is_overloaded", "slow_down", "server_error"] do
    @tag provider_code: provider_code
    test "connection-bound compact preserves #{provider_code} terminal semantics without automatic replay",
         %{provider_code: provider_code} do
      anchor = "resp_connection_bound_auth_anchor"

      # Strict finite scenario: the anchor and the connection-bound compact both
      # ride the first physical connection; there is no /oauth/token entry and no
      # retry entry, so a provider refresh or a reconnect fails the fixture as an
      # unexpected extra request.
      upstream =
        start_upstream(
          # provenance: synthetic_adversarial
          FakeUpstream.strict_sequence([
            FakeUpstream.expect_request(
              method: "WEBSOCKET",
              websocket_connection_ordinal: 1,
              json: [valid: true, equals: %{"type" => "response.create"}],
              respond: completed_websocket_frames(anchor)
            ),
            FakeUpstream.expect_request(
              method: "WEBSOCKET",
              websocket_connection_ordinal: 1,
              json: [
                valid: true,
                equals: %{"type" => "response.create", "previous_response_id" => anchor}
              ],
              respond:
                FakeUpstream.websocket_text_frames([
                  CodexPooler.JSON.encode!(%{
                    "type" => "response.failed",
                    "response" => %{
                      "status" => "failed",
                      "error" => %{
                        "code" => provider_code,
                        "param" => "reasoning.effort",
                        "message" => @raw_sentinel
                      }
                    }
                  })
                ])
            )
          ])
        )

      setup = gateway_setup(upstream, compact?: true)

      assert {:ok, _secret} =
               Upstreams.store_encrypted_secret(setup.identity, %{
                 secret_kind: "refresh_token",
                 plaintext: "synthetic-compact-refresh-token"
               })

      {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

      assert {:ok,
              %{
                codex_session: session,
                upstream_websocket_session: upstream_websocket_session
              }} = Websocket.prepare_websocket_session(auth)

      request_options =
        Websocket.websocket_response_options(
          %{request_id: "connection-bound-auth-policy"},
          session,
          upstream_websocket_session,
          true
        )

      assert :ok =
               Service.execute_websocket_response(
                 auth,
                 ordinary_payload(setup, anchor),
                 request_options,
                 fn _frame -> :ok end
               )

      result =
        Service.execute_websocket_response(
          auth,
          compact_payload(setup, anchor),
          request_options,
          fn frame -> send(self(), {:unexpected_native_frame, frame}) end
        )

      assert FakeUpstream.count(upstream) == 2
      refute Enum.any?(FakeUpstream.requests(upstream), &(&1.path == "/oauth/token"))
      assert FakeUpstream.http_request_count(upstream) == 0
      assert FakeUpstream.websocket_connection_count(upstream) == 1

      compact_request =
        Repo.one!(
          from(request in Request,
            where:
              request.pool_id == ^setup.pool.id and
                request.endpoint == "/backend-api/codex/responses/compact"
          )
        )

      assert compact_request.status == "failed"
      assert compact_request.retry_count == 0
      refute Map.has_key?(compact_request.request_metadata || %{}, "auth_refresh")

      assert [compact_attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^compact_request.id))

      assert compact_attempt.status == "failed"
      refute compact_attempt.retryable

      assert Repo.aggregate(
               from(entry in LedgerEntry,
                 where: entry.request_id == ^compact_request.id and entry.entry_kind == "settlement"
               ),
               :count
             ) == 1

      assert :ok = result
      assert_received {:unexpected_native_frame, terminal_frame}

      assert %{
               "type" => "response.failed",
               "response" => %{"error" => %{"code" => ^provider_code}}
             } = CodexPooler.JSON.decode!(terminal_frame)

      refute terminal_frame =~ @raw_sentinel
      refute inspect({compact_request, compact_attempt}) =~ @raw_sentinel
      refute inspect({compact_request, compact_attempt}) =~ "synthetic-compact-refresh-token"
      assert :ok = FakeUpstream.verify!(upstream)
    end
  end

  # Codex uses the code and complete message together to decide whether to trim audio history.
  @combined_audio "The combined audio input is too large."
  @generic_compact_error "upstream rejected the compact request"
  for {name, code, message, expected} <- [
        {:combined, "audio_too_large", @combined_audio, @combined_audio},
        {:recording, "audio_too_large", "The audio input is too large.", "The audio input is too large."},
        {:recording_too_long, "audio_too_large", "The audio input is too long.", "The audio input is too long."},
        {:measured_duration, "audio_too_large", "Audio duration 1260.01 exceeds maximum duration of 1200.0.", "The audio input is too long."},
        {:measured_file_size, "audio_too_large", "Audio must be less than 100.0 MB in size.", "The audio input is too large."},
        {:unrecognized, "audio_too_large", @combined_audio <> " " <> @raw_sentinel, @generic_compact_error},
        {:different_code, "invalid_audio", @combined_audio, @generic_compact_error},
        {:wrapped, "audio_too_large", "  " <> @combined_audio <> "  ", @combined_audio},
        {:split_carrier, "audio_too_large", @combined_audio, @generic_compact_error}
      ] do
    @tag :compaction_audio_limit
    test "anchored native compaction reports #{name} audio limit on the client websocket" do
      code = unquote(code)
      anchor = "resp_audio_compact_anchor"
      error = %{"code" => code, "param" => "input", "message" => unquote(message)}
      terminal = audio_limit_terminal(unquote(name), error)

      upstream =
        start_upstream(
          # provenance: synthetic; both frames use the connection that produced the anchor
          FakeUpstream.strict_sequence([
            FakeUpstream.expect_request(method: "WEBSOCKET", websocket_connection_ordinal: 1, json: [valid: true, forbidden: ["previous_response_id"]], respond: completed_websocket_frames(anchor)),
            FakeUpstream.expect_request(method: "WEBSOCKET", websocket_connection_ordinal: 1, json: [valid: true, equals: %{"previous_response_id" => anchor, "input.1.type" => "compaction_trigger"}], respond: FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(terminal)]))
          ])
        )

      setup = gateway_setup(upstream, compact?: true)
      {conn, ws, ref} = public_websocket_connect!(start_public_endpoint!(), setup, "audio-limit", "/backend-api/codex/responses")

      try do
        turn = %{"request_kind" => "turn", "turn_id" => "audio-anchor-turn", "window_id" => "native-window-#{setup.pool.id}", "context_window_id" => setup.pool.id, "window_number" => 1}
        opener = ordinary_payload(setup, anchor) |> CodexPooler.JSON.decode!() |> put_in(["client_metadata", "x-codex-turn-metadata"], CodexPooler.JSON.encode!(turn)) |> CodexPooler.JSON.encode!()
        {conn, ws} = public_websocket_send_text!(conn, ws, ref, opener)
        {conn, ws, frame} = public_websocket_receive_text!(conn, ws, ref)
        assert %{"type" => "response.completed", "response" => %{"id" => ^anchor}} = CodexPooler.JSON.decode!(frame)

        {conn, ws} = public_websocket_send_text!(conn, ws, ref, compact_payload(setup, anchor))
        {_conn, _ws, frame} = public_websocket_receive_text!(conn, ws, ref)
        expected_error = %{"code" => code, "param" => "input", "message" => unquote(expected)}
        assert %{"type" => "response.failed", "response" => %{"status" => "failed", "error" => ^expected_error}, "error" => ^expected_error} = CodexPooler.JSON.decode!(frame)
        refute frame =~ @raw_sentinel
        assert %{websocket_generation: 2, http_generation: 0} = FakeUpstream.physical_counts(upstream)
        assert FakeUpstream.websocket_connection_count(upstream) == 1
        assert :ok = FakeUpstream.verify!(upstream)

        compact_id = Repo.one!(from r in Request, where: r.pool_id == ^setup.pool.id and r.endpoint == "/backend-api/codex/responses/compact", select: r.id)
        {compact, attempt, _turn, _settlement, _fact} = await_forwarding_persistence!(compact_id, nil, "failed")
        assert compact.retry_count == 0
        refute attempt.retryable
        metadata = CodexPooler.JSON.encode!([compact.request_metadata, attempt.response_metadata])
        refute metadata =~ @raw_sentinel
        refute metadata =~ unquote(message)
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  defp audio_limit_terminal(:wrapped, error), do: %{"type" => "error", "status" => 400, "error" => error}

  defp audio_limit_terminal(:split_carrier, error) do
    {message, nested} = Map.pop!(error, "message")
    %{"type" => "error", "status" => 400, "error" => nested, "message" => message}
  end

  defp audio_limit_terminal(_name, error), do: %{"type" => "response.failed", "response" => %{"status" => "failed", "error" => error}}

  test "connection-bound compact suppresses pre-visible close reconnect" do
    anchor = "resp_connection_bound_close_anchor"

    # Strict finite scenario: the anchor and the connection-bound compact both
    # ride the first physical connection, and the compact's pre-visible close
    # has no retry entry, so a reconnect fails the fixture as an unexpected
    # extra request.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}],
            respond: completed_websocket_frames(anchor)
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"type" => "response.create", "previous_response_id" => anchor}
            ],
            respond: FakeUpstream.websocket_sse_then_close([])
          )
        ])
      )

    setup = gateway_setup(upstream, compact?: true)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok,
            %{
              codex_session: session,
              upstream_websocket_session: upstream_websocket_session
            }} = Websocket.prepare_websocket_session(auth)

    request_options =
      Websocket.websocket_response_options(
        %{request_id: "connection-bound-close-policy"},
        session,
        upstream_websocket_session,
        true
      )

    assert :ok =
             Service.execute_websocket_response(
               auth,
               ordinary_payload(setup, anchor),
               request_options,
               fn _frame -> :ok end
             )

    assert {:error, %{code: _code}} =
             Service.execute_websocket_response(
               auth,
               compact_payload(setup, anchor),
               request_options,
               fn frame -> send(self(), {:unexpected_native_frame, frame}) end
             )

    assert FakeUpstream.count(upstream) == 2
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert FakeUpstream.http_request_count(upstream) == 0
    refute_received {:unexpected_native_frame, _frame}

    compact_request =
      Repo.one!(
        from(request in Request,
          where:
            request.pool_id == ^setup.pool.id and
              request.endpoint == "/backend-api/codex/responses/compact"
        )
      )

    assert compact_request.status == "failed"
    assert compact_request.retry_count == 0

    assert [compact_attempt] =
             Repo.all(from(attempt in Attempt, where: attempt.request_id == ^compact_request.id))

    assert compact_attempt.status == "failed"
    refute compact_attempt.retryable

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^compact_request.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 1

    assert_health(setup.assignment, compact_request, "upstream_stream_error", :failed)
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "full-history native compact retry after an incremental stream close does not become a duplicate turn" do
    anchor = "resp_incremental_retry_anchor"

    upstream =
      start_upstream(
        # Strict finite scenario: the anchored compact fails on the first
        # connection, the client-authored full-history retry must arrive on a
        # replacement connection without the anchor, and nothing else is sent.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}],
            respond: completed_websocket_frames(anchor)
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"type" => "response.create", "previous_response_id" => anchor}
            ],
            respond: FakeUpstream.websocket_sse_then_close([])
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 2,
            json: [
              valid: true,
              equals: %{"type" => "response.create"},
              forbidden: ["previous_response_id"]
            ],
            respond: successful_compaction_frames("incremental_retry")
          )
        ])
      )

    setup = gateway_setup(upstream, compact?: true)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{codex_session: session, upstream_websocket_session: upstream_websocket_session}} =
             Websocket.prepare_websocket_session(auth)

    options =
      Websocket.websocket_response_options(
        %{request_id: "incremental-compact-retry"},
        session,
        upstream_websocket_session,
        true
      )

    assert :ok =
             Service.execute_websocket_response(
               auth,
               ordinary_payload(setup, anchor),
               options,
               fn _frame -> :ok end
             )

    payload =
      setup
      |> compact_payload(anchor)
      |> CodexPooler.JSON.decode!()
      |> Map.put("input", [
        %{"type" => "function_call_output", "call_id" => "call_synthetic_retry", "output" => ""},
        %{"type" => "compaction_trigger"}
      ])
      |> CodexPooler.JSON.encode!()

    assert {:ok, metadata} =
             NativeCodexTurnMetadata.parse(CodexPooler.JSON.decode!(payload), session.id)

    options = RequestOptions.put_payload_context(options, native_codex_turn_metadata: metadata)

    {result, log} =
      with_log([level: :warning], fn ->
        Service.execute_websocket_response(auth, payload, options, fn _frame -> :ok end)
      end)

    assert {:error, %{code: "upstream_request_failed"}} = result
    assert event_count(log, "compact terminal decision") == 1
    assert log =~ "source_stage=transport_failure"
    assert log =~ "code=upstream_request_failed"
    assert log =~ "status=502"
    assert log =~ "terminal_type=transport_failure"
    assert log =~ "param_state=absent"
    assert log =~ "elapsed_ms="

    assert FakeUpstream.count(upstream) == 2
    assert FakeUpstream.http_request_count(upstream) == 0

    request =
      Repo.one!(
        from(request in Request,
          where:
            request.pool_id == ^setup.pool.id and
              request.endpoint == "/backend-api/codex/responses/compact"
        )
      )

    full_history_retry_payload =
      payload
      |> CodexPooler.JSON.decode!()
      |> Map.delete("previous_response_id")
      |> CodexPooler.JSON.encode!()

    assert {:ok, prepared_retry} =
             Service.prepare_websocket_response(
               full_history_retry_payload,
               RequestOptions.capture_api_key_runtime_epoch(options, auth),
               fn frame -> send(self(), {:retry_frame, frame}) end
             )

    # This lower-level service fixture enters without the owner's admission,
    # so the anchored compaction took the claim its own frame derived.
    # Production records an admitted anchored compaction under the claim its
    # full-history resend derives (findings#206 row 206-310), bound to the
    # compaction's window (findings#270 row 270-351), and the owner's policy
    # meets the resend through the request holding that claim (row 270-354):
    # the predecessor is given that persisted shape.
    request =
      request
      |> Ecto.Changeset.change(correlation_id: prepared_retry.request_options.continuity.request_claim_key)
      |> Repo.update!()

    assert request.status == "failed"
    assert request.last_error_code == "upstream_stream_error"
    assert String.starts_with?(request.correlation_id, "codex-request:")

    assert [%{status: "failed"}] =
             Repo.all(from(t in CodexTurn, where: t.request_id == ^request.id))

    assert {:ok,
            %{
              intent: :fresh,
              lifecycle: %{client_retry_predecessor_request_id: predecessor_request_id}
            } = intent} = Service.prepare_replay_intent(auth, prepared_retry)

    assert predecessor_request_id == request.id
    refreshed_session = Repo.reload!(session)

    lifecycle =
      Map.merge(intent.lifecycle, %{
        owner_idle_validated?: true,
        owner_lease_token: refreshed_session.owner_lease_token,
        owner_instance_id: refreshed_session.owner_instance_id
      })

    assert {:ok, admitted_retry} =
             WebsocketCodec.attach_replay_intent(
               prepared_retry,
               intent.authorization_binding,
               lifecycle
             )

    assert {:ok, %{status: 200} = retry_result} =
             Service.execute_prepared_websocket_response(auth, admitted_retry, true)

    assert :ok =
             WebsocketCodec.deliver_result(retry_result, fn frame ->
               send(self(), {:retry_frame, frame})
             end)

    assert_receive {:retry_frame, done_frame}, @detection_timeout_ms
    assert_receive {:retry_frame, completed_frame}, @detection_timeout_ms

    assert %{"type" => "response.output_item.done", "item" => item} =
             CodexPooler.JSON.decode!(done_frame)

    assert item["type"] == "compaction"

    assert %{
             "type" => "response.completed",
             "response" => %{"status" => "completed", "output" => [^item]}
           } = CodexPooler.JSON.decode!(completed_frame)

    assert [_, _, retry_upstream_request] = FakeUpstream.requests(upstream)
    assert retry_upstream_request.method == "WEBSOCKET"

    refute Map.has_key?(
             CodexPooler.JSON.decode!(retry_upstream_request.body),
             "previous_response_id"
           )

    assert FakeUpstream.http_request_count(upstream) == 0
    assert_compaction_retry_successor!(request, session.id)

    assert {:ok, repeated_retry} =
             Service.prepare_websocket_response(
               full_history_retry_payload,
               RequestOptions.capture_api_key_runtime_epoch(options, auth),
               fn _frame -> flunk("preparing a resend must not emit compaction output") end
             )

    # A resend of the compaction under its claim is read as proof that the
    # served retry's reply was lost, so it chains onto that retry, as with
    # owner forwarding off (findings#270 row 270-237 (a)). It used to be
    # refused `duplicate_turn`, which sent the released client to HTTPS for
    # the rest of its session. Preparing it sends nothing.
    [%RequestClientRetryLink{successor_request_id: served_retry}] = Repo.all(from(link in RequestClientRetryLink, where: link.predecessor_request_id == ^request.id))

    assert {:ok, %{intent: :fresh, lifecycle: %{client_retry_predecessor_request_id: ^served_retry}}} =
             Service.prepare_replay_intent(auth, repeated_retry)

    assert FakeUpstream.count(upstream) == 3
    assert :ok = FakeUpstream.verify!(upstream)
    assert_compaction_retry_successor!(request, session.id)
  end

  defp event_count(log, message), do: length(String.split(log, message)) - 1

  defp assert_compaction_retry_successor!(predecessor, session_id) do
    assert [link] =
             Repo.all(
               from(link in RequestClientRetryLink,
                 where: link.predecessor_request_id == ^predecessor.id
               )
             )

    successor = Repo.get!(Request, link.successor_request_id)
    assert successor.status == "succeeded"
    assert successor.endpoint == predecessor.endpoint
    assert successor.transport == "websocket"
    assert successor.id != predecessor.id
    assert successor.correlation_id != predecessor.correlation_id
    assert Repo.get!(Request, predecessor.id).status == "failed"

    assert Repo.aggregate(
             from(request in Request,
               where:
                 request.pool_id == ^predecessor.pool_id and
                   request.endpoint == ^predecessor.endpoint
             ),
             :count
           ) == 2

    for {request, status} <- [{predecessor, "failed"}, {successor, "succeeded"}] do
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert attempt.status == status
      assert [turn] = Repo.all(from(t in CodexTurn, where: t.request_id == ^request.id))
      assert turn.status == status
      assert turn.codex_session_id == session_id
      assert turn.final_attempt_id == attempt.id

      assert Repo.aggregate(
               from(entry in LedgerEntry,
                 where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
               ),
               :count
             ) == 1
    end

    successor
  end

  defp execute_failure(first_mode, opts \\ []) do
    first_upstream = start_upstream(first_mode)

    second_upstream = start_upstream(first_mode)

    setup = gateway_setup(first_upstream, compact?: true)

    second =
      gateway_upstream(setup.pool, second_upstream, "upstream-token-second-candidate", compact?: true)

    prime_routing_quota!(second.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    model = put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
    setup = %{setup | model: model}
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    {:ok, session} = Websocket.start_codex_session(auth, %{})

    request_options =
      native_options(session, compact_payload(setup), %{
        request_id:
          seed_preferring_assignment(
            [setup.assignment.id, second.assignment.id],
            setup.assignment.id
          ),
        receive_timeout: Keyword.get(opts, :receive_timeout, 5_000)
      })

    result =
      Service.execute_websocket_response(
        auth,
        compact_payload(setup),
        request_options,
        fn frame -> send(self(), {:native_frame, frame}) end
      )

    error =
      case result do
        :ok -> nil
        {:error, error} -> error
      end

    {selected_upstream, selected_assignment, unselected_upstream} =
      case {FakeUpstream.count(first_upstream), FakeUpstream.count(second_upstream)} do
        {1, 0} -> {first_upstream, setup.assignment, second_upstream}
        {0, 1} -> {second_upstream, second.assignment, first_upstream}
      end

    %{
      error: error,
      selected_assignment: selected_assignment,
      selected_upstream: selected_upstream,
      session: session,
      setup: setup,
      unselected_upstream: unselected_upstream
    }
  end

  defp assert_provider_failure_frame(result, source_event_type, code, param) do
    assert_receive {:native_frame, frame}, @detection_timeout_ms
    decoded = CodexPooler.JSON.decode!(frame)

    case source_event_type do
      "response.incomplete" ->
        assert decoded == %{
                 "type" => "response.incomplete",
                 "response" => %{
                   "status" => "incomplete",
                   "incomplete_details" => %{"reason" => code}
                 }
               }

      _failure ->
        expected_error =
          %{"code" => code, "message" => "upstream rejected the compact request"}
          |> maybe_put_expected_param(param)

        assert decoded == %{
                 "type" => "response.failed",
                 "error" => expected_error,
                 "response" => %{"status" => "failed", "error" => expected_error}
               }
    end

    refute_receive {:native_frame, _extra_frame}
    refute frame =~ @raw_sentinel
    refute inspect(result) =~ @raw_sentinel
  end

  defp maybe_put_expected_param(error, nil), do: error
  defp maybe_put_expected_param(error, param), do: Map.put(error, "param", param)

  defp assert_failure_contract(result, expected_code, opts) do
    diagnostics = Keyword.fetch!(opts, :diagnostics)
    health = Keyword.fetch!(opts, :health)

    assert FakeUpstream.count(result.selected_upstream) == 1
    assert FakeUpstream.count(result.unselected_upstream) == 0
    assert FakeUpstream.http_request_count(result.selected_upstream) == 0
    assert FakeUpstream.websocket_connection_count(result.selected_upstream) == 1

    assert [request] =
             Repo.all(from(request in Request, where: request.pool_id == ^result.setup.pool.id))

    assert request.status == "failed"
    assert request.last_error_code == expected_code
    assert request.retry_count == 0

    assert [attempt] =
             Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

    assert attempt.pool_upstream_assignment_id == result.selected_assignment.id
    assert attempt.status == "failed"
    assert attempt.network_error_code == expected_code
    refute attempt.retryable
    if expected_code == "budget_reached", do: assert(attempt.response_metadata["session_budget_terminal"] == true)

    assert [turn] =
             Repo.all(
               from(turn in CodexTurn,
                 where: turn.codex_session_id == ^result.session.id and turn.request_id == ^request.id
               )
             )

    assert turn.status == "failed"
    assert turn.error_code == expected_code
    assert turn.final_attempt_id == attempt.id

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 1

    assert_diagnostics(attempt.response_metadata, diagnostics)
    assert_health(result.selected_assignment, request, expected_code, health)

    persisted = inspect({request, attempt, turn})
    refute persisted =~ @raw_sentinel
    refute persisted =~ "synthetic-native-encrypted"
    refute persisted =~ "malformed-optional-id"
    refute persisted =~ "malformed-optional-turn-id"
  end

  test "anchored compact confirmation without owner provenance refuses instead of crashing" do
    anchor = "resp_confirmation_provenance_anchor"

    upstream =
      start_upstream(
        # Strict finite scenario: the lineage turn carries no native turn
        # metadata, so nothing arms the owner, and the anchored compact that
        # follows is the only other send.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"type" => "response.create"},
              forbidden: ["previous_response_id"]
            ],
            respond: completed_websocket_frames(anchor)
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"type" => "response.create", "previous_response_id" => anchor}
            ],
            respond: successful_compaction_frames("confirmation_provenance")
          )
        ])
      )

    setup = gateway_setup(upstream, compact?: true)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{codex_session: session, upstream_websocket_session: owner}} =
             Websocket.prepare_websocket_session(auth)

    options =
      Websocket.websocket_response_options(
        %{request_id: "compact-confirmation-provenance"},
        session,
        owner,
        true
      )

    assert :ok =
             Service.execute_websocket_response(
               auth,
               ordinary_payload(setup, anchor),
               options,
               fn _frame -> :ok end
             )

    # Nothing armed the owner, so a real socket reservation answers
    # :owner_unavailable and the incremental compact runs with neither an
    # admission capability nor a first-compact collection: the production shape
    # that crashed the websocket response task in findings#257.
    assert {:error, :owner_unavailable} =
             UpstreamWebsocketSession.compaction_reservation_snapshot(owner)

    payload = compact_payload(setup, anchor)

    assert {:ok, %NativeCodexTurnMetadata{request_kind: :compaction} = metadata} =
             NativeCodexTurnMetadata.parse(CodexPooler.JSON.decode!(payload), session.id)

    compact_options =
      RequestOptions.put_payload_context(options, native_codex_turn_metadata: metadata)

    assert RequestOptions.native_compaction_admission(compact_options) == :none
    assert is_nil(compact_options.first_compact_collection)

    {result, log} =
      with_log([level: :warning], fn ->
        Service.execute_websocket_response(auth, payload, compact_options, fn frame ->
          send(self(), {:unexpected_native_frame, frame})
        end)
      end)

    assert {:error,
            %{
              status: 502,
              code: "invalid_compaction_response",
              message: "upstream compact stream was invalid"
            }} = result

    refute_received {:unexpected_native_frame, _frame}
    assert log =~ "native compact confirmation refused"
    assert log =~ "reason=missing_confirmation_provenance"
    assert log =~ "compaction_input_mode=incremental"
    refute log =~ "BadMapError"

    assert :ok = FakeUpstream.verify!(upstream)
    assert FakeUpstream.count(upstream) == 2
    assert FakeUpstream.http_request_count(upstream) == 0

    compact_request =
      Repo.one!(
        from(request in Request,
          where:
            request.pool_id == ^setup.pool.id and
              request.endpoint == "/backend-api/codex/responses/compact"
        )
      )

    # The upstream compact turn really did run and settle, so the refusal is
    # client-visible only: it must never rewrite the settled accounting rows.
    assert compact_request.status == "succeeded"
    assert compact_request.retry_count == 0

    assert [compact_attempt] =
             Repo.all(from(attempt in Attempt, where: attempt.request_id == ^compact_request.id))

    assert compact_attempt.status == "succeeded"

    assert [compact_turn] =
             Repo.all(from(turn in CodexTurn, where: turn.request_id == ^compact_request.id))

    assert compact_turn.status == "succeeded"

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^compact_request.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 1
  end

  defp assert_diagnostics(metadata, {upstream_code, event_type, error_param}) do
    assert Map.get(metadata, "upstream_error_code") == upstream_code
    assert Map.get(metadata, "stream_terminal_type") == event_type
    assert Map.get(metadata, "upstream_error_param") == error_param
  end

  defp assert_transport_failure(result, source, phase) do
    attempt =
      Repo.one!(
        from(attempt in Attempt,
          where: attempt.pool_upstream_assignment_id == ^result.selected_assignment.id
        )
      )

    assert %{
             "termination_source" => ^source,
             "phase" => ^phase,
             "terminal_seen" => false
           } = attempt.response_metadata["transport_failure"]
  end

  defp assert_health(selected_assignment, request, expected_code, :failed) do
    assert get_in(request.request_metadata, ["routing", "demotion_reason"]) == expected_code

    assert [demotion] =
             Repo.all(
               from(demotion in BridgeDemotion,
                 where: demotion.pool_id == ^request.pool_id
               )
             )

    assert demotion.pool_upstream_assignment_id == selected_assignment.id
    assert demotion.reason_code == expected_code
    assert demotion.status == "active"
    assert demotion.metadata == %{"source" => "gateway_failure"}

    assert [circuit] =
             Repo.all(
               from(circuit in RoutingCircuitState,
                 where: circuit.pool_id == ^request.pool_id
               )
             )

    assert circuit.pool_upstream_assignment_id == selected_assignment.id
    assert circuit.reason_code == expected_code
    assert circuit.failure_count == 1
  end

  defp assert_health(_setup, request, _expected_code, :neutral) do
    refute get_in(request.request_metadata, ["routing", "demotion_reason"])

    assert Repo.all(from(demotion in BridgeDemotion, where: demotion.pool_id == ^request.pool_id)) ==
             []

    assert Repo.all(from(circuit in RoutingCircuitState, where: circuit.pool_id == ^request.pool_id)) == []
  end

  defp compact_payload(setup) do
    compact_payload(setup, nil)
  end

  defp compact_payload(setup, anchor) do
    CodexPooler.JSON.encode!(
      %{
        "type" => "response.create",
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{"type" => "message", "role" => "user", "content" => "synthetic compact input"},
          %{"type" => "compaction_trigger"}
        ],
        "stream" => true,
        "generate" => true,
        "client_metadata" => %{
          "x-codex-turn-metadata" =>
            CodexPooler.JSON.encode!(%{
              "turn_id" => "native-compact-#{setup.pool.id}",
              "window_id" => "native-window-#{setup.pool.id}",
              "context_window_id" => setup.pool.id,
              "window_number" => 1,
              "request_kind" => "compaction",
              "compaction" => %{
                "trigger" => "auto",
                "reason" => "context_limit",
                "implementation" => "responses_compaction_v2",
                "phase" => "pre_turn",
                "strategy" => "memento"
              }
            })
        }
      }
      |> maybe_put_previous_response_id(anchor)
    )
  end

  defp native_options(session, payload, attrs \\ %{}) do
    assert {:ok, %NativeCodexTurnMetadata{request_kind: :compaction} = metadata} =
             NativeCodexTurnMetadata.parse(CodexPooler.JSON.decode!(payload), session.id)

    for digest <- [
          metadata.semantic_turn_key,
          metadata.window_id_digest,
          metadata.context_window_id_digest
        ] do
      assert is_binary(digest) and byte_size(digest) == 32
    end

    owner = start_supervised!({UpstreamWebsocketSession, []}, id: make_ref())

    attrs
    |> Websocket.websocket_response_options(session, owner, true)
    |> RequestOptions.put_payload_context(native_codex_turn_metadata: metadata)
  end

  defp ordinary_payload(setup, response_id) do
    CodexPooler.JSON.encode!(%{
      "type" => "response.create",
      "model" => setup.model.exposed_model_id,
      "input" => [%{"type" => "message", "role" => "user", "content" => "synthetic lineage"}],
      "stream" => true,
      "generate" => true,
      "client_metadata" => %{"synthetic_response_id" => response_id}
    })
  end

  defp maybe_put_previous_response_id(payload, nil), do: payload

  defp maybe_put_previous_response_id(payload, anchor),
    do: Map.put(payload, "previous_response_id", anchor)

  # Native websocket frames for strict expectations, which reject SSE-derived
  # websocket shortcuts.
  defp completed_websocket_frames(response_id) do
    FakeUpstream.websocket_text_frames([
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => response_id, "status" => "completed", "output" => []}
      })
    ])
  end

  defp successful_compaction_frames(suffix) do
    {"response.output_item.done", item_event} =
      native_compaction_item_event(%{
        "type" => "compaction",
        "encrypted_content" => "synthetic-native-encrypted-#{suffix}"
      })

    FakeUpstream.websocket_text_frames([
      CodexPooler.JSON.encode!(item_event),
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_#{suffix}", "status" => "completed"}
      })
    ])
  end

  defp native_compaction_item_event(item \\ nil)

  defp native_compaction_item_event(nil) do
    native_compaction_item_event(%{
      "type" => "compaction",
      "encrypted_content" => "synthetic-native-encrypted",
      "id" => "cmp_valid_native_id",
      "internal_chat_message_metadata_passthrough" => %{
        "turn_id" => "turn_valid_native_id",
        "ignored" => @raw_sentinel
      },
      "summary" => @raw_sentinel
    })
  end

  defp native_compaction_item_event(item) do
    {"response.output_item.done",
     %{
       "type" => "response.output_item.done",
       "item" => item
     }}
  end

  defp response_failed do
    %{
      "type" => "response.failed",
      "response" => %{
        "status" => "failed",
        "error" => %{
          "code" => "context_length_exceeded",
          "param" => "input",
          "message" => @raw_sentinel
        }
      }
    }
  end

  defp failure_coded_incomplete do
    %{
      "type" => "response.incomplete",
      "response" => %{
        "status" => "incomplete",
        "error" => %{
          "code" => "server_error",
          "param" => "input",
          "message" => @raw_sentinel
        }
      }
    }
  end

  defp top_level_error do
    %{
      "type" => "error",
      "error" => %{
        "code" => "invalid_request",
        "param" => "input",
        "message" => @raw_sentinel
      }
    }
  end

  defp ordinary_incomplete do
    %{
      "type" => "response.incomplete",
      "response" => %{
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "max_output_tokens"},
        "metadata" => %{"ignored" => @raw_sentinel}
      }
    }
  end
end
