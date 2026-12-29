defmodule CodexPooler.CompatibilityMatrixTest do
  use ExUnit.Case, async: true

  alias CodexPooler.CompatibilityMatrix
  alias CodexPooler.Gateway.Metadata.CatalogRepresentation
  alias CodexPooler.Gateway.Metadata.CodexModelDecodeContract
  alias CodexPooler.Gateway.Runtime.Finalization.ValidationRejection
  alias CodexPooler.Pools.RoutingSettings

  describe "catalog and Responses runtime contract" do
    test "pins provider-attested windowless routing below reset-bearing quota evidence" do
      feature = CompatibilityMatrix.by_slug!(:degraded_routing)
      fixture = CompatibilityMatrix.fixture!(:degraded_routing)

      assert feature.quota_evidence == %{
               normal_authority: "fresh_reset_bearing_windows",
               lower_priority_fallback: "provider_attested_windowless_availability",
               operator_or_sku_gate: false,
               synthetic_window_or_reset: false
             }

      assert fixture.windowless_provider_availability == %{
               routing_state: "windowless_provider_available",
               required_metadata: ["version", "state", "observed_at", "credential_epoch"],
               requires_current_credential_epoch: true,
               requires_fresh_observation: true,
               requires_no_account_window_evidence: true,
               precedence: "below_reset_bearing_windows",
               fabricated_window_or_reset: false
             }

      assert fixture.fail_closed == %{
               status: 503,
               blocked_error_code: "quota_exhausted",
               unavailable_error_code: "quota_evidence_unavailable",
               states: [
                 "provider_blocked",
                 "provider_unknown",
                 "stale_provider_availability",
                 "credential_epoch_mismatch",
                 "malformed_provider_availability",
                 "applicable_model_or_additional_blocker"
               ]
             }
    end

    test "distinguishes public terminal compaction triggers from the unsupported compact route" do
      fixture = CompatibilityMatrix.fixture!(:responses_chat)

      assert fixture.compaction_recovery_boundary.public_v1_compaction_trigger == %{
               client_route: "/v1/responses",
               surfaces: ["http_json", "http_sse", "responses_websocket"],
               upstream_endpoint: "/backend-api/codex/responses",
               accounting_endpoint: "/backend-api/codex/responses/compact",
               admission_endpoint: "/v1/responses",
               route_class: "proxy_compact",
               websocket_admission: %{
                 outer_route_class: "proxy_websocket",
                 nested_route_class: "proxy_compact",
                 timing: "after_coercion_before_compact_execution",
                 completion: "local_websocket_completion"
               },
               transport_contracts: public_compaction_transport_contracts(),
               closed_item: %{"type" => "compaction_trigger"},
               valid_trigger: "exactly_one_final_after_visible_input_or_alone_on_anchored_websocket",
               malformed_trigger: %{status: 400, param: "input", upstream_dispatch: false},
               retained: ["final_compaction_trigger"],
               strips: ["include", "prompt_cache_options"],
               upstream_payload: %{
                 mode: "responses_sse",
                 terminal_trigger: "retained",
                 store: false,
                 stream: true
               },
               response_adaptation: %{
                 upstream: "responses_sse",
                 downstream: %{
                   http_json: ["response"],
                   http_sse: [
                     "response.created",
                     "response.output_item.added",
                     "response.output_item.done",
                     "response.completed",
                     "[DONE]"
                   ],
                   responses_websocket: [
                     "response.created",
                     "response.output_item.added",
                     "response.output_item.done",
                     "response.completed"
                   ]
                 }
               },
               public_compact_route_supported: false,
               hidden_replay: false,
               public_item_id: %{
                 upstream_nonblank_string: "preserved",
                 absent_null_or_blank: "cmp_ plus 40 hex of a domain-separated SHA-256 of encrypted_content",
                 replay: "a derived id is dropped before upstream dispatch"
               }
             }
    end

    test "pins the V2/native compaction split and provider-unsupported evidence" do
      fixture = CompatibilityMatrix.fixture!(:responses_chat)
      boundary = fixture.compaction_recovery_boundary

      assert boundary.backend_compaction_trigger.upstream_payload == %{
               mode: "responses_sse",
               terminal_trigger: "retained",
               store: false,
               stream: true
             }

      assert boundary.backend_compaction_trigger.direct_compact_preservation.upstream_payload ==
               %{
                 compaction_trigger: "omitted",
                 store: "omitted",
                 stream: "omitted"
               }

      assert boundary.native_fallback.provider_unsupported == %{
               request: %{
                 admitted: true,
                 endpoint: "/backend-api/codex/responses/compact",
                 last_error_code: "upstream_status",
                 response_status_code: 404,
                 status: "failed"
               },
               attempt: %{
                 matching_request_id: true,
                 status: "failed",
                 upstream_status_code: 404
               },
               local_route_404: false
             }

      assert boundary.native_fallback.omp_terminal ==
               "configured_local_fallback_from_pinned_configuration"
    end

    @tag :compatibility_contract
    test "pins semantic V2 classification and honest harness applicability" do
      boundary =
        CompatibilityMatrix.fixture!(:responses_chat).compaction_recovery_boundary

      assert boundary.backend_compaction_trigger.result_classification == %{
               source: "request_input_compaction_trigger",
               marker: "terminal_compaction_trigger",
               additive_metadata: "ignored",
               returned_compaction_items: "not_inspected"
             }

      assert boundary.harness_applicability == %{
               codex: %{
                 version: "rust-v0.153.3",
                 peeled_commit: "b1a547b1f73ce86205d9222ac19cff334b3b7a2e",
                 sanitized_fixtures: [
                   "test/fixtures/codex/rust-v0.153.3-b1a547b1f73ce86205d9222ac19cff334b3b7a2e/remote_compaction_v2_request.json",
                   "test/fixtures/codex/rust-v0.153.3-b1a547b1f73ce86205d9222ac19cff334b3b7a2e/remote_compaction_v2_incremental_request.json"
                 ],
                 applicability: "native_v2",
                 classifier_authority: true,
                 verification: "commit_blocking"
               },
               omp: %{
                 version: "18.0.4",
                 applicability: "distinct_v2_and_configured_direct_fallback_adapter",
                 classifier_authority: false
               },
               cursor: %{
                 applicability: "http_sse_openai_base_url_override",
                 support: "local_contract_tested",
                 request: %{
                   path: "/v1/chat/completions",
                   shape: "responses_shaped_body"
                 },
                 response: %{formats: ["chat_completions_json", "chat_completions_sse"]},
                 classifier_authority: false,
                 websocket_support: false,
                 compaction_support: false,
                 verification: "authenticated_live_smoke_required",
                 verified: false
               },
               opencode: %{
                 applicability: "http_and_websocket_replay_only",
                 classifier_authority: false
               },
               hermes: %{
                 applicability: "no_independent_native_classifier_authority",
                 classifier_authority: false
               },
               pi: %{
                 applicability: "native_remote_compaction_unverified",
                 classifier_authority: false,
                 verification: "not_applicable"
               }
             }
    end

    test "pins Cursor's unverified HTTP/SSE base-URL override contract" do
      assert get_in(CompatibilityMatrix.fixture!(:responses_chat), [
               :compaction_recovery_boundary,
               :harness_applicability,
               :cursor
             ]) == %{
               applicability: "http_sse_openai_base_url_override",
               support: "local_contract_tested",
               request: %{
                 path: "/v1/chat/completions",
                 shape: "responses_shaped_body"
               },
               response: %{formats: ["chat_completions_json", "chat_completions_sse"]},
               classifier_authority: false,
               websocket_support: false,
               compaction_support: false,
               verification: "authenticated_live_smoke_required",
               verified: false
             }
    end

    test "pins the native websocket compaction bridge as a closed machine contract" do
      bridge =
        CompatibilityMatrix.fixture!(:responses_chat).compaction_recovery_boundary
        |> get_in([:backend_compaction_trigger, :websocket_bridge])

      assert bridge == native_websocket_compaction_bridge_contract()
    end

    test "pins semantic opaque-anchor lineage and authentic smoke evidence" do
      lineage =
        CompatibilityMatrix.fixture!(:responses_chat).compaction_recovery_boundary.anchor_lineage_and_smoke

      assert lineage == %{
               explicit_anchor: "preserve_nonblank_opaque_top_level_anchor_semantically",
               no_anchor: "send_full_history",
               provenance: %{
                 stages: ["downstream", "projection", "upstream"],
                 durable_output: "bounded_safe_projection_only",
                 client_proof: "post_projection_absence_is_not_client_proof"
               },
               routing: %{
                 anchored_continuation: "assignment_hard_pin",
                 unavailable_assignment: "fail_closed_without_fallback",
                 recovery: "new_full_history_request_without_anchor"
               },
               authentic_smoke: %{
                 client: "exact_released_codex_app_server",
                 provider_modes: [
                   "http_only_full_history_control",
                   "websocket_anchored_compaction"
                 ],
                 required_lifecycle: [
                   "tool_execution",
                   "automatic_same_turn_compaction",
                   "anchored_compact_request",
                   "compact_terminal",
                   "same_turn_final_response",
                   "correlated_accounting_and_cleanup"
                 ],
                 insufficient_evidence: ["client_exit_zero", "receipt_without_lifecycle"]
               }
             }
    end

    test "keeps the issue-101 private-native detail projections narrow and generic redaction intact" do
      fixture = CompatibilityMatrix.fixture!(:misalignment_policy_violation)

      assert fixture.eligibility == %{
               immediate_pre_stream_http_json: %{
                 routes: ["/backend-api/codex/responses", "/backend-api/codex/v1/responses"],
                 statuses: [400, 403],
                 exact_error_code: "misalignment_policy_violation",
                 stream_true_rejected_before_sse_starts: true,
                 optional_fields: ["error_type", "detailed_explanation", "steer.message"]
               },
               private_native_app_server_response_failed_sse: %{
                 routes: ["/backend-api/codex/responses", "/backend-api/codex/v1/responses"],
                 statuses: [400, 403],
                 exact_error_code: "misalignment_policy_violation",
                 stream_true: true,
                 terminal_event: "response.failed",
                 optional_fields: ["error_type", "detailed_explanation", "steer.message"]
               }
             }

      assert fixture.lifecycle == %{
               retryable: false,
               health_neutral: true,
               demotion: false,
               circuit_failure: false,
               settlement: "exactly_once"
             }

      assert fixture.public_error == %{
               code: "misalignment_policy_violation",
               type: "invalid_request_error",
               message: "nonblank_provider_message_or_fixed_safe_fallback",
               provider_param: false,
               provider_body: false,
               provider_siblings: false
             }

      assert fixture.durable_metadata == %{
               exact_code: true,
               accounting_message: "fixed",
               bounded_facts_only: true,
               raw_provider_message: false,
               raw_provider_body: false
             }

      assert fixture.redaction == %{
               native_websocket: false,
               native_compact: false,
               public_v1_responses_chat_sse_websocket: false,
               generic_errors: false,
               logs: false,
               request_or_attempt_metadata: false,
               audit: false,
               telemetry: false,
               receipts: false,
               stored_errors: false,
               durable_event_history: false
             }

      assert fixture.generic_provider_errors == %{
               message: "upstream request failed",
               type: "server_error",
               unchanged: true
             }
    end

    test "pins fast as a priority alias without collapsing relay and translation fidelity" do
      backend = CompatibilityMatrix.by_slug!(:backend_fast_service_tier)
      translated = CompatibilityMatrix.by_slug!(:responses_chat)

      assert backend.current == :canonical_priority_routing_alias
      assert backend.contract =~ "fast to upstream priority"

      assert backend.contract =~
               "relay provider bytes, frames, and service-tier vocabulary unchanged"

      assert translated.contract =~
               "accept client service_tier fast as canonical upstream priority"

      assert translated.contract =~ "preserve literal provider service_tier output"
    end

    test "keeps ultrafast Responses-only behind advertised candidate metadata" do
      fixture = CompatibilityMatrix.fixture!(:responses_chat)

      assert fixture.service_tier_boundary == %{
               ultrafast: %{
                 accepted_surfaces: [
                   %{method: :post, path: "/backend-api/codex/responses", transport: "http_sse"},
                   %{method: :get, path: "/backend-api/codex/responses", transport: "websocket"},
                   %{method: :post, path: "/v1/responses", transport: "http_json"},
                   %{method: :post, path: "/v1/responses", transport: "http_sse"},
                   %{method: :get, path: "/v1/responses", transport: "responses_websocket"}
                 ],
                 candidate_metadata: %{
                   required: true,
                   advertised_fields: ["service_tiers", "additional_speed_tiers"],
                   required_literal: "ultrafast",
                   eligible_candidates: "only_exact_ultrafast_advertisements"
                 },
                 api_key_enforcement: true,
                 mixed_pool_routing: "compatible_service_tier_variants_only",
                 catalog_tier_source: "pristine_routable_superset_with_unchanged_default",
                 literal_vocabulary: %{
                   returned_service_tier: "ultrafast",
                   accounting_fields: [
                     "requested_service_tier",
                     "actual_service_tier",
                     "service_tier"
                   ]
                 }
               },
               chat_completions: %{
                 method: :post,
                 path: "/v1/chat/completions",
                 accepted: false,
                 rejection: %{
                   status: 400,
                   code: "invalid_request",
                   param: "service_tier",
                   upstream_dispatch: false
                 }
               },
               fast_priority_alias: %{
                 client_literal: "fast",
                 upstream_literal: "priority",
                 unchanged: true
               }
             }
    end

    test "states that a public /v1 Responses SSE terminal-only stream is opened with the Responses grammar" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)

      assert feature.contract =~ "preceded by the Responses stream grammar"
      assert feature.contract =~ "nothing is synthesized once the upstream relayed an output item or a text delta"
      assert feature.contract =~ "reasoning content is never surfaced as output text"
    end

    test "states that a replayed public fallback item id is dropped before upstream dispatch" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)

      assert feature.contract =~ "carries the fallback id <type>_<output_index>"
      assert feature.contract =~ "whose id is exactly its own type's fallback id"
      assert feature.contract =~ "provider ids and every other id are forwarded unchanged"
    end

    test "states that a bridged provider 4xx refusal answers like the HTTP path" do
      feature = CompatibilityMatrix.by_slug!(:upstream_websocket_bridge)

      assert feature.contract =~ "answers the public client with the same HTTP status and OpenAI error body as the HTTP path and records the same rejection fields on the websocket attempt, without HTTP resubmission"
    end

    test "states that an anchored public turn is served only on the connection that produced its anchor" do
      feature = CompatibilityMatrix.by_slug!(:upstream_websocket_bridge)

      assert feature.contract =~ "a turn anchored on previous_response_id is bound to its owner connection"
      assert feature.contract =~ "answers the public client 400 previous_response_not_found with param previous_response_id"
      assert feature.contract =~ "is answered with the same error before any upstream call"
    end

    test "states that the public SSE relays only the public Responses stream vocabulary" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)

      assert feature.contract =~ "relays only the public Responses stream vocabulary, response.* events, the error terminal and keepalive"
      assert feature.contract =~ "responsesapi.websocket_timing are dropped before sequence numbering"
    end

    test "states that the public websocket relays only the public Responses stream vocabulary" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)

      assert feature.contract =~ "The public GET /v1/responses websocket relays the same vocabulary, response.* events and the error event, on direct and owner-forwarded turns"
      assert feature.contract =~ "drops codex.* controls, responsesapi.* events and typeless non-terminal frames before sequence numbering"
    end

    test "states that a provider 4xx refusal reaches the public websocket as the HTTP path's error" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)

      assert feature.contract =~ "reaches a public GET /v1/responses websocket client as the websocket error event with that status and the error object a streaming POST /v1/responses answers over HTTP"
      assert feature.contract =~ "the websocket attempt records the same rejection fields; a 429, a 5xx and those two codes keep the masked response.failed"
    end

    test "states that a replayed call item named by its own call_id is dropped before upstream dispatch" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)

      assert feature.contract =~ "carries its own call_id when it has one"
      assert feature.contract =~ "function_call, custom_tool_call, shell_call or shell_call_output item whose id equals its own call_id reaches the upstream without an id"
    end

    test "states that public /v1 surfaces relay no provider event header objects" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)
      fixture = CompatibilityMatrix.fixture!(:v1_supported_surface)

      assert feature.contract =~ "relay no provider event header objects"
      assert feature.contract =~ "dropped from every relayed event, terminal or not"

      assert fixture.provider_event_headers == %{
               surfaces: [
                 %{method: :post, path: "/v1/responses", transport: "http_sse"},
                 %{method: :get, path: "/v1/responses", transport: "responses_websocket"}
               ],
               dropped_keys: ["headers", "response.headers"],
               scope: "every_relayed_event",
               native_websocket_with_snapshot: "projected_native_controls_only"
             }
    end

    test "states that a streamed terminal the provider sent with an empty output lists the delivered items" do
      feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)
      fixture = CompatibilityMatrix.fixture!(:v1_supported_surface)

      assert feature.contract =~ "whose output the provider sent empty or absent carries the items the stream delivered in response.output_item.done, ordered by output_index"
      assert feature.contract =~ "a non-empty terminal output is relayed as sent"
      assert feature.contract =~ "the native backend routes relay the provider's terminal unchanged"
      assert fixture.streamed_terminal_output.terminals == ["response.completed", "response.incomplete"]
      assert fixture.streamed_terminal_output.serving_modes == ["full", "lite"]
    end

    @tag :hosted_shell_history
    test "makes hosted shell history replay boundaries machine-readable" do
      feature = CompatibilityMatrix.by_slug!(:responses_chat)
      fixture = CompatibilityMatrix.fixture!(:responses_chat)
      v1_feature = CompatibilityMatrix.by_slug!(:v1_supported_surface)

      assert feature.hosted_shell_history_contract =~ "closed-key hosted-shell history replay"
      assert feature.hosted_shell_history_contract =~ "without executing commands"
      assert feature.hosted_shell_history_contract =~ "shell tool declarations"
      assert feature.hosted_shell_history_contract =~ "local shell"
      assert feature.hosted_shell_history_contract =~ "remote MCP"

      assert fixture.hosted_shell_history == %{
               accepted_items: ["shell_call", "shell_call_output"],
               request_policy: %{
                 closed_key_objects: [
                   "shell_call",
                   "shell_call.action",
                   "shell_call.caller",
                   "shell_call.environment",
                   "shell_call.environment.skills[]",
                   "shell_call_output",
                   "shell_call_output.caller",
                   "shell_call_output.output[]",
                   "shell_call_output.output[].outcome"
                 ],
                 unknown_or_response_only_keys: "rejected",
                 upstream_open_properties: "not_admitted"
               },
               input_items: %{
                 shell_call: %{
                   required: ["type", "call_id", "action"],
                   optional_nullable: ["id", "caller", "status", "environment"],
                   action: %{
                     required: ["commands"],
                     optional_nullable: ["timeout_ms", "max_output_length"],
                     commands: "string_array_empty_allowed"
                   },
                   caller: %{
                     accepted: ["null", "direct", "program"],
                     direct_exact_keys: ["type"],
                     program_required: ["type", "caller_id"]
                   },
                   environment: %{
                     accepted: ["null", "local", "container_reference"],
                     local_optional: ["skills"],
                     local_skill_required: ["name", "description", "path"],
                     container_required: ["type", "container_id"]
                   }
                 },
                 shell_call_output: %{
                   required: ["type", "call_id", "output"],
                   optional_nullable: ["id", "caller", "status", "max_output_length"],
                   output_chunk_required: ["stdout", "stderr", "outcome"],
                   outcomes: %{
                     timeout: ["type"],
                     exit: ["type", "exit_code"]
                   }
                 }
               },
               codepoint_limits: %{
                 call_id: %{minimum: 1, maximum: 64},
                 program_caller_id: %{minimum: 1, maximum: 64},
                 stdout: %{maximum: 10_485_760},
                 stderr: %{maximum: 10_485_760},
                 local_skills: %{maximum_items: 200}
               },
               status_values: ["in_progress", "completed", "incomplete", nil],
               edge_semantics: %{
                 empty_allowed: [
                   "action.commands",
                   "shell_call_output.output",
                   "id",
                   "container_id",
                   "local_skill.name",
                   "local_skill.description",
                   "local_skill.path"
                 ],
                 signed_integer_fields: [
                   "action.timeout_ms",
                   "action.max_output_length",
                   "shell_call_output.max_output_length",
                   "shell_call_output.output[].outcome.exit_code"
                 ]
               },
               continuation: %{
                 stateless_full_history_replay: "accepted",
                 previous_response_id_semantic_tool_output: "producing_websocket_connection_only",
                 call_output_pairing: "not_enforced",
                 item_order: "not_enforced"
               },
               relay: %{
                 event_types: [
                   "response.shell_call_command.added",
                   "response.shell_call_command.delta",
                   "response.shell_call_command.done",
                   "response.shell_call_output_content.delta",
                   "response.shell_call_output_content.done"
                 ],
                 normalization: %{
                   sequence_number: "existing_public_responses_normalization_only",
                   stream_id: "existing_public_responses_websocket_addition_only"
                 }
               },
               privacy: %{
                 mode: "metadata_only",
                 command_persisted: false,
                 output_persisted: false,
                 command_logged: false,
                 output_logged: false
               },
               exclusions: %{
                 command_execution: false,
                 shell_tool_declarations: false,
                 local_shell_history: false,
                 remote_mcp: false,
                 command_index_accumulation: false,
                 full_openai_hosted_tool_parity: false
               }
             }

      assert v1_feature.contract =~ "hosted-shell history replay"
      assert v1_feature.contract =~ "does not execute commands"
      assert v1_feature.contract =~ "shell tool declarations"
      assert v1_feature.contract =~ "local shell"
      assert v1_feature.contract =~ "remote MCP"
    end

    @tag :external_issues_229_231
    test "makes backend model catalog ETag derivation and surface capacity machine-readable" do
      feature = CompatibilityMatrix.by_slug!(:backend_models_etag)
      fixture = CompatibilityMatrix.fixture!(:backend_models_etag)
      {since, through} = CodexModelDecodeContract.verified_range()
      version = fn {major, minor, patch} -> "#{major}.#{minor}.#{patch}" end
      expected_window = {version.(since), version.(through)}

      assert feature.current == :policy_visible_body_digest

      assert feature.routes == [
               %{method: :get, path: "/backend-api/codex/models"},
               %{method: :get, path: "/backend-api/codex/v1/models"}
             ]

      assert fixture == %{
               header: "etag",
               digest_input: "policy_visible_native_catalog_body",
               digest: "sha256_deterministic_canonical_json",
               format: "weak_cp_models_v1",
               aliases_share_exact_body_and_token: true,
               cache_coherence: "eventual_after_successful_responses_token",
               context_window_policy: %{
                 default: "selected_upstream_default",
                 maximum: "selected_upstream_maximum",
                 compaction: "preserved_including_absent_or_null",
                 pricing: "does_not_change_context_or_etag",
                 explicit_operator_override: "retained"
               },
               instructions_representation: %{
                 selector: "codex_build_user_agent",
                 template_only_since: "0.148.0",
                 template_only: "base_instructions_dropped_when_instructions_template_is_a_string",
                 verbatim: "older_0_147_0_or_non_codex_user_agent",
                 etag_input: "served_representation",
                 vary_header: "user-agent",
                 client_version_query: :ignored,
                 decode_checked: %{
                   window: expected_window,
                   window_version: "whole_version_prereleases_included",
                   body: "template_only_minus_entries_the_client_cannot_decode",
                   left_out_model: %{advertised: false, routable: true},
                   operator_log: "codex catalog entry left out",
                   log_fields: ["pool_id", "model", "fields"]
                 },
                 turn_selector: "codex_build_user_agent"
               }
             }

      assert fixture.instructions_representation.template_only_since ==
               CatalogRepresentation.template_only_since()

      assert fixture.instructions_representation.decode_checked.window == expected_window
      assert CatalogRepresentation.for_user_agent("codex_cli_rs/#{version.(since)} (Linux 6.8.0; x86_64) unknown") == :decode_checked
      assert CatalogRepresentation.for_user_agent("codex_cli_rs/#{version.(through)} (Linux 6.8.0; x86_64) unknown") == :decode_checked
      assert feature.contract =~ "receives the decode_checked representation"
      assert feature.contract =~ "a left-out model is not advertised to that client but stays routable"

      assert feature.contract =~ "the ETag is the digest of the representation actually served"

      assert feature.canonical_partition.new_turn_capacity == %{
               backend_codex_catalog_driven: "selected_partition_only",
               translated_openai_responses: "all_valid_canonical_assignments"
             }

      # Presentation and default hints that drift between accounts without
      # changing how a turn executes; `priority` is the picker's sort order
      # (findings#305 row 498-6). Moves with `CanonicalModelSource`'s
      # `@digest_excluded_keys`.
      assert feature.canonical_partition.digest_excluded_hints == ["default_reasoning_level", "default_service_tier", "description", "priority", "visibility"]

      assert feature.canonical_partition.shell_type == %{
               equivalent_known_values: ["default", "local", "shell_command", "unified_exec"],
               digest_value: "shell_command",
               disabled: "separate_partition",
               non_collapsing_values: ["unknown", "missing", "malformed"]
             }

      assert feature.canonical_partition.quota_routing == %{
               snapshot: "one_shared_candidate_identity_snapshot",
               classification: "independent_per_model",
               input: "quota_evidence_only"
             }

      assert feature.canonical_partition.selection_rank == [
               "quota_routable_member_count_desc",
               "partition_member_count_desc",
               "anchor_created_at_asc",
               "anchor_assignment_id_asc"
             ]

      assert feature.canonical_partition.selection == "largest_quota_routable_partition"

      assert feature.canonical_partition.selection_fallback ==
               "largest_partition_when_none_routable"

      assert feature.canonical_partition.reasoning_variants == %{
               stable_catalog_projection: "routable_capability_family_reasoning_union",
               canonical_allowance: "all_reasoning_variants_in_quota_selected_capability_family",
               native_turn_selection: "post_eligibility_assignment_advertising_effective_known_effort",
               non_reasoning_capability_boundary: "never_crossed",
               no_advertiser_fallback: "quota_selected_partition",
               circuit_state_input: false
             }

      assert feature.canonical_partition.pinned_continuation == %{
               valid_canonical_hard_pin: "may_cross_partition",
               malformed_or_retired_source: "unavailable"
             }

      assert feature.canonical_partition.selected_partition_quota_refusal == %{
               held_back_partition: "route_filtered_once_before_reservation",
               connection_bound_compaction: "selected_partition_refusal",
               non_quota_refusal: "selected_partition_refusal",
               pool_refusal_exclusions: "both_partitions_held_back_marked",
               summary_counts: ["selected_routable_count", "held_back_routable_count"],
               summary_markers: %{
                 held_back_fallback: ["pre_dispatch", "after_refusal"],
                 held_back_fallback_outcome: ["admitted", "pool_refusal"],
                 held_back_skip_reason: ["runtime_incompatible", "connection_bound_compaction", "file_affinity", "compact_unsupported", "hard_pin", "non_quota_refusal"]
               }
             }

      assert feature.contract =~
               "first runs its held-back families once through the same quota filtering"

      assert feature.contract =~
               "same policy-visible native catalog body and deterministic weak ETag"

      assert feature.contract =~
               "backend Codex catalog-driven new turns use the selected capability family"

      assert feature.contract =~
               "translated OpenAI Responses capacity includes all valid canonical assignments"

      assert feature.contract =~ "unknown, missing, or malformed values do not silently collapse"
      assert feature.contract =~ "classifies it independently per model"
    end

    test "pins exact backend Responses catalog header equality and exclusions" do
      feature = CompatibilityMatrix.by_slug!(:backend_responses_etag)
      fixture = CompatibilityMatrix.fixture!(:backend_responses_etag)

      assert feature.current == :predispatch_catalog_snapshot
      assert fixture.header == "x-models-etag"
      assert fixture.equals == "authenticated_backend_models_etag"
      assert fixture.http_json == :excluded
      assert fixture.http_sse == %{surface: :response_header, authority: :request_snapshot}

      assert fixture.websocket == %{
               upgrade: %{
                 surface: :response_header,
                 authority: :backward_compatible_connection_open
               },
               turn: %{
                 surface: :codex_response_metadata_event,
                 authority: :current_turn_snapshot,
                 event_type: "codex.response.metadata"
               }
             }

      assert fixture.snapshot_lifetime == %{
               http: :request,
               websocket: :response_create_turn,
               retry: :preserve,
               native_replay: :preserve,
               owner_forwarding: :preserve,
               next_websocket_turn: :reresolve
             }

      assert fixture.upstream_etag_relay == false
      assert fixture.representation_selector == "user_agent_package_version"
      assert feature.contract =~ "package version after the originator in the request User-Agent"
      assert feature.contract =~ "selected by the same function from the same header as that catalog fetch"

      assert fixture.provider_metadata_event == %{
               order: :after_pooler_event,
               x_models_etag: :removed,
               consumer_etag_source: :metadata_event_carrying_x_models_etag
             }

      assert fixture.included_routes == [
               "/backend-api/codex/responses",
               "/backend-api/codex/v1/responses"
             ]

      assert fixture.excluded_surfaces == [
               "backend_json",
               "backend_compact",
               "public_v1",
               "usage",
               "unauthenticated",
               "unrelated_routes"
             ]
    end

    test "pins the final noncompact envelope and compact exclusion" do
      feature = CompatibilityMatrix.by_slug!(:backend_responses_envelope)
      fixture = CompatibilityMatrix.fixture!(:backend_responses_envelope)

      assert feature.current == :final_noncompact_backend_envelope

      assert feature.routes == [
               %{method: :post, path: "/backend-api/codex/responses"},
               %{method: :post, path: "/backend-api/codex/v1/responses"},
               %{
                 method: :get,
                 path: "/backend-api/codex/responses",
                 transport: "websocket"
               },
               %{
                 method: :get,
                 path: "/backend-api/codex/v1/responses",
                 transport: "websocket"
               },
               %{method: :post, path: "/backend-api/codex/v1/chat/completions"},
               %{method: :post, path: "/v1/responses", translation: "backend_responses"},
               %{
                 method: :get,
                 path: "/v1/responses",
                 transport: "websocket",
                 translation: "backend_responses"
               },
               %{
                 method: :post,
                 path: "/v1/chat/completions",
                 translation: "backend_responses"
               }
             ]

      assert fixture.noncompact.reasoning == "map"
      assert fixture.noncompact.encrypted_include == "reasoning.encrypted_content"
      assert fixture.noncompact.encrypted_include_count == 1
      assert fixture.noncompact.idempotent_after_json_round_trip == true
      assert fixture.compact.applies_noncompact_envelope == false
      assert fixture.compact.preserves_existing_shape == true
    end

    test "pins safe detail-only upstream error parameter projection" do
      feature = CompatibilityMatrix.by_slug!(:upstream_error_param)
      fixture = CompatibilityMatrix.fixture!(:upstream_error_param)

      assert feature.current == :sanitized_failed_attempt_detail
      assert fixture.field == "upstream_error_param"
      assert fixture.source == "decoded_upstream_error_envelope"
      assert fixture.projection == "failed_attempt_detail_only"
      assert fixture.max_bytes == 160
      assert fixture.allowed_shape == "field_name_or_index_path"
      assert fixture.invalid_or_successful_attempt == "omitted"
      assert fixture.raw_error_message_or_value == "never_projected"
    end

    test "pins bounded terminal failure diagnostics as attempt detail only" do
      feature = CompatibilityMatrix.by_slug!(:terminal_failure_diagnostics)
      fixture = CompatibilityMatrix.fixture!(:terminal_failure_diagnostics)

      assert feature.current == :bounded_terminal_failure_attempt_detail
      assert feature.routes == CompatibilityMatrix.by_slug!(:upstream_error_param).routes

      assert fixture.fields ==
               ~w(upstream_error_code stream_terminal_type compaction_invalid_reason upstream_error_param)

      assert fixture.projection == "failed_and_retryable_failed_attempt_detail_only"
      assert fixture.readable_identifier == "strict_ascii_80_bytes_or_less_cleartext"
      assert fixture.malformed_identifier == "sha256_12"
      assert fixture.invalid_or_successful_or_historical_attempt == "omitted"
      assert fixture.raw_provider_message_body_or_frame == "never_projected"
    end

    test "pins bounded rejection metadata extraction and publication" do
      feature = CompatibilityMatrix.by_slug!(:rejection_metadata)
      fixture = CompatibilityMatrix.fixture!(:rejection_metadata)

      assert feature.current == :bounded_non_429_4xx_rejection_metadata
      assert feature.routes == CompatibilityMatrix.by_slug!(:upstream_error_param).routes
      assert fixture.source == "private_stream_drain_then_materialized_body"
      assert fixture.projection == "failed_attempt_detail_only"
      assert fixture.max_body_bytes == 65_536
      assert fixture.message_bytes_max == 1_024
      assert fixture.fields == ~w(
               rejection_error_code
               rejection_error_type
               rejection_error_param
               rejection_message_present
               rejection_message_bytes
               rejection_supported_values_state
               rejection_supported_values
             )
      assert fixture.invalid_shapes == "omitted"
      assert fixture.raw_error_message_or_body == "never_projected"
    end

    test "pins the bounded upstream validation rejection relay" do
      feature = CompatibilityMatrix.by_slug!(:upstream_validation_rejection_relay)
      fixture = CompatibilityMatrix.fixture!(:upstream_validation_rejection_relay)

      assert feature.current == :bounded_allowlisted_validation_rejection_relay
      assert feature.fixture == :upstream_validation_rejection_relay

      assert fixture.codes ==
               ValidationRejection.relayable_codes()

      assert fixture.upstream_status == 400
      assert fixture.error_type == "invalid_request_error"
      assert fixture.source == CompatibilityMatrix.fixture!(:rejection_metadata).source
      assert fixture.relayed_fields == ~w(type code param message)
      assert fixture.message == "pooler_authored_from_code_and_param"
      assert fixture.supported_values.codes == ValidationRejection.supported_values_codes()
      assert fixture.supported_values.max_values == 12
      assert fixture.supported_values.message_max_bytes == 2_048
      assert fixture.supported_values.rejected_or_earlier_quoted_values == "excluded"
      assert fixture.supported_values.persisted_as == "rejection_supported_values"
      assert fixture.supported_values.states == ~w(present none unparseable)
      assert fixture.supported_values.relayed_under_explicit_full_override == true
      assert fixture.chat_param == "client_field_for_adapter_renames_else_upstream_path"
      assert fixture.provider_message_forwarded == false
      assert fixture.native_streaming_body == "native_json_error_envelope"
      # A materialized native body is the Pooler envelope too since
      # findings#254 row 254-54, and a native 400 outside the relay answers the
      # Pooler refusal error instead of an empty streaming body or the provider
      # body (row 254-70).
      assert fixture.native_materialized_body == "native_json_error_envelope"
      assert fixture.native_non_relayable_400_body == "pooler_refusal_error_from_sanitized_tokens"
      # A native final 4xx answers as that error with status 400 naming the
      # upstream status (row 254-80).
      assert fixture.native_final_4xx_refusal == %{answered_status: 400, statuses: "402..499 except 408 and 429", message_names_upstream_status: true, serving_modes: :all, recorded_status: :upstream}
      assert fixture.public_v1_body == "openai_error_object"
      # The Codex backend refuses previous_response_id on HTTP with a detail
      # body, relayed as the parameter it names (findings#232 row 232-275).
      assert fixture.unsupported_parameter_detail.relayed_code in ValidationRejection.relayable_codes()
      assert fixture.unsupported_parameter_detail.other_detail_text == "not_relayed"
      assert :detail_body in fixture.unchanged_scopes
      refute :explicit_full_override in fixture.unchanged_scopes
      # The Codex backend's websocket sends the refusals it answers over HTTP with a code as a wrapped error with the
      # HTTP message as text and no code and no param; the text is read for the code and field (findings#336).
      assert :websocket_text_outside_the_read_templates in fixture.unchanged_scopes
      refute :websocket_frames in fixture.unchanged_scopes

      reading = fixture.websocket_frame_reading
      assert reading.provider_message_forwarded == false
      assert reading.provider_code_or_param_on_frame == "never_replaced"
      assert Map.values(reading.bracket_kind_codes) -- ValidationRejection.relayable_codes() == []
      assert for({_template, %{code: code}} <- reading.payload_message_codes, do: code) -- ValidationRejection.relayable_codes() == []
      assert reading.detail_texts["Unsupported parameter: <path>"] in ValidationRejection.relayable_codes()
      assert reading.unsupported_tool_type.relayed == false
      assert CompatibilityMatrix.by_slug!(:upstream_validation_rejection_relay).contract =~ "A wrapped websocket error frame of the same refusal"
      assert fixture.accounting_error_code == "upstream_status"
      assert fixture.retry == false
      assert fixture.routing_health == :unchanged
    end

    test "Full supported-values response example agrees with both published references" do
      fixture = CompatibilityMatrix.fixture!(:upstream_validation_rejection_relay)
      full = CompatibilityMatrix.fixture!(:pool_model_serving_modes).full_rejection_diagnostic

      assert fixture.supported_values.relayed_under_explicit_full_override
      assert full.supported_values_suffix_relayed
      assert fixture.supported_values.serving_modes == ~w(auto lite full)

      mode_contract =
        Enum.map_join(fixture.supported_values.serving_modes, ", ", &String.capitalize/1) <>
          " relay the same bounded supported-values list from persisted attempt metadata."

      for slug <- [:pool_model_serving_modes, :upstream_validation_rejection_relay] do
        assert CompatibilityMatrix.by_slug!(slug).contract =~ mode_contract
      end

      assert fixture.full_supported_values_example == %{
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "unsupported_value",
                 "param" => "reasoning.effort",
                 "message" => "upstream rejected parameter reasoning.effort (unsupported_value); supported values: low, medium, high"
               }
             }

      for page <- ~w(responses-lite-vs-full runtime-routes) do
        path = Path.join("docs-site/src/content/docs/reference", page <> ".mdx")
        assert File.read!(path) =~ mode_contract
        examples = Regex.scan(~r/```json\n(.*?)\n```/s, File.read!(path), capture: :all_but_first)

        assert Enum.any?(examples, fn [json] ->
                 CodexPooler.JSON.decode(json) == {:ok, fixture.full_supported_values_example}
               end),
               "#{path} must publish the executable Full supported-values response example"
      end
    end
  end

  describe "Responses tool compatibility contract" do
    @tag :responses_allowed_tools
    test "keeps allowed-tools independent from executable custom and chat choices" do
      feature = CompatibilityMatrix.by_slug!(:responses_allowed_tools)
      fixture = CompatibilityMatrix.fixture!(:responses_allowed_tools)

      assert feature.status == :supported
      assert feature.current == :declaration_backed_full_mode_choice
      assert feature.categories == [:route, :auth, :error, :streaming, :ownership]
      assert feature.future_routes == []
      assert feature.fixture == :responses_allowed_tools
      assert feature.routes == responses_allowed_tools_routes()
      assert feature.contract == responses_allowed_tools_summary()
      assert fixture == responses_allowed_tools_contract()
    end

    test "closes paired and named standalone function output shapes" do
      function_output =
        CompatibilityMatrix.fixture!(:responses_chat).programmatic_tool_calling.input_items.function_call_output

      assert function_output == function_call_output_contract()
    end

    test "separates executable custom tools from replay and translates Chat" do
      feature = CompatibilityMatrix.by_slug!(:responses_executable_custom_tools)
      fixture = CompatibilityMatrix.fixture!(:responses_executable_custom_tools)

      assert feature.current == :responses_and_chat_custom_tool_admission
      assert feature.contract =~ "custom replay is a separate input-item contract"
      assert feature.contract =~ "without parsing free-form input as JSON"
      assert feature.contract =~ "selected model and upstream account"
      assert fixture.required_keys == ["type", "name"]
      assert fixture.allowed_callers == ["direct", "programmatic"]
      assert fixture.allowed_callers_null == true

      assert fixture.typed_choice == %{
               exact_keys: ["type", "name"],
               resolves_same_kind: true,
               full_mode: "preserved",
               lite_mode: "rejected_unsupported_parameter_before_dispatch",
               lite_rejection_scope: "map_shaped_tool_choice_except_named_function",
               lite_rejection_lanes: [
                 "direct_public_responses",
                 "chat_completions",
                 "backend_codex"
               ]
             }

      assert fixture.custom_replay_contract == "separate_input_item_shape"
      assert fixture.chat_supported == true

      assert fixture.chat == %{
               request_definition: "nested_type_and_custom",
               optional_definition_fields: ["description", "format"],
               typed_choice: "nested_type_and_custom_name",
               upstream_translation: "flat_responses_custom",
               completed_output: "nested_chat_custom_call",
               streamed_input: "free_form_fragments_not_json_parsed",
               replay: "custom_tool_call_and_custom_tool_call_output"
             }

      assert fixture.broad_openai_tool_parity == false
    end

    test "keeps strict missing-type repair outside non-strict lowering" do
      lowering = CompatibilityMatrix.fixture!(:function_tool_schema_lowering)
      repair = CompatibilityMatrix.fixture!(:direct_responses_strict_schema_repair)

      assert lowering.strict_function_tools_lowered == false
      assert lowering.strict_structured_outputs_lowered == false
      assert repair.strict_function_tools_lowered == false
      assert repair.strict_structured_outputs_lowered == false
      assert repair.inserted_types == ["object", "array"]

      assert repair.target_tool_shapes == [
               "top_level_flat_function",
               "namespace_child_flat_function"
             ]

      assert repair.public_explicit_type_vocabulary ==
               ~w(null boolean object array number integer string)

      assert repair.exclusions == [
               "parameters_root",
               "explicit_type",
               "refs",
               "definition_tables",
               "combinators_and_descendants",
               "annotations_and_unknown_keywords",
               "ambiguous_or_incomplete_evidence",
               "strict_structured_outputs",
               "chat",
               "native_nested_function_shapes",
               "backend_routes"
             ]
    end

    test "pins every public strict object-root rejection and preservation category" do
      feature = CompatibilityMatrix.by_slug!(:public_strict_schema_object_roots)
      fixture = CompatibilityMatrix.fixture!(:public_strict_schema_object_roots)

      assert length(feature.routes) == 4

      assert fixture.strict_target_shapes == [
               "text.format.schema",
               "response_format.json_schema.schema",
               "tools[].parameters",
               "tools[].function.parameters",
               "tools[].tools[].parameters"
             ]

      assert fixture.rejected_root_families == [
               "omitted_type",
               "primitive_type",
               "array_type",
               "singleton_type_array",
               "nullable_object_type_union",
               "root_ref",
               "root_any_of",
               "object_with_root_any_of"
             ]

      assert fixture.accepted_nested_constructs == [
               "local_refs",
               "recursive_refs",
               "primitives",
               "arrays",
               "nullable_unions",
               "any_of",
               "one_of",
               "all_of"
             ]

      assert fixture.accepted_definition_dialects == ["$defs", "definitions"]

      assert fixture.errors.function_parameters == %{
               status: 400,
               code: "invalid_function_parameters",
               root_params: [
                 "tools.0.parameters",
                 "tools.0.function.parameters",
                 "tools.0.tools.0.parameters"
               ]
             }

      assert fixture.preservation == %{
               non_strict_structured_output: "unchanged",
               non_strict_function_parameters: "unchanged",
               direct_responses_nested_missing_type_repair: "unchanged",
               native_backend_strict_array_root: "unchanged",
               native_backend_strict_local_root_ref: "unchanged"
             }

      assert fixture.native_backend_exclusions == [
               "/backend-api/codex/responses",
               "/backend-api/codex/v1/responses",
               "/backend-api/codex/responses websocket",
               "/backend-api/codex/v1/responses websocket"
             ]

      assert fixture.privacy == "schema_shape_only"
      refute Map.has_key?(fixture, :json)
      refute Map.has_key?(fixture, :request_body)
    end
  end

  describe "tool-output preservation compatibility contract" do
    test "keeps accepted bytes, adapter boundaries and privacy explicit" do
      feature = CompatibilityMatrix.by_slug!(:tool_output_preservation)
      fixture = CompatibilityMatrix.fixture!(:tool_output_preservation)
      assert feature.status == :supported
      assert feature.current == :accepted_tool_output_byte_preservation
      assert fixture.behavior == "accepted_output_bytes_preserved"
      assert fixture.adapter_oracle == "original_strings_or_ordered_concatenated_text_parts"
      assert fixture.serving_modes == ["full", "lite"]
      assert fixture.call_ids == "preserved"
      assert fixture.item_order == "preserved"
      assert fixture.privacy == %{raw_outputs_stored: false, raw_response_bodies_stored: false, new_compression_metadata: false, metadata_only: true}
    end

    test "keeps delivery routes and unsupported public compact explicit" do
      feature = CompatibilityMatrix.by_slug!(:tool_output_preservation)
      fixture = CompatibilityMatrix.fixture!(:tool_output_preservation)

      assert feature.routes == [
               %{method: :post, path: "/backend-api/codex/responses"},
               %{method: :post, path: "/backend-api/codex/v1/responses"},
               %{method: :post, path: "/backend-api/codex/v1/chat/completions"},
               %{method: :post, path: "/v1/responses"},
               %{method: :post, path: "/v1/chat/completions"},
               %{method: :post, path: "/backend-api/codex/responses/compact"},
               %{method: :post, path: "/backend-api/codex/v1/responses/compact"},
               %{method: :get, path: "/backend-api/codex/responses", transport: "websocket"},
               %{method: :get, path: "/backend-api/codex/v1/responses", transport: "websocket"},
               %{method: :get, path: "/v1/responses", transport: "websocket"}
             ]

      assert fixture.public_unsupported_compact == %{method: :post, path: "/v1/responses/compact", status: 404, error_code: "unsupported_endpoint", upstream_dispatch: false}
    end
  end

  describe "upstream websocket bridge compatibility contract" do
    test "pins terminal delivery, committed no-fallback, and atomic metadata handoff" do
      feature = CompatibilityMatrix.by_slug!(:upstream_websocket_bridge)
      fixture = CompatibilityMatrix.fixture!(:upstream_websocket_bridge)

      assert feature.contract =~ "private owner barrier"
      assert feature.contract =~ "without HTTP fallback or automatic replay"
      assert feature.contract =~ "atomic one-shot metadata handoff"
      assert feature.contract =~ "health-neutral"

      assert fixture.fallback.upstream_committed == "no_http_fallback_or_automatic_replay"

      assert fixture.terminal_delivery == %{
               barrier: "private_owner_terminal_delivery",
               terminal_classes: ["completed", "failed", "incomplete", "error"],
               settlement: "after_terminal_send_success",
               timeout_ms: 1_000,
               timeout_reason: "upstream_websocket_terminal_delivery_timeout",
               timeout_phase: "terminal_delivery",
               timeout_state: %{
                 upstream_committed: true,
                 terminal_seen: true,
                 terminal_forwarded: false
               },
               invalidation_scope: "current_physical_connection_only",
               settlements: 1
             }

      assert fixture.metadata_handoff == %{
               operation: "atomic_one_shot_take",
               clears_after_take: true,
               second_take: %{upstream_websocket_connection: nil, transport_failure: nil},
               upstream_websocket_connection_fields: [
                 "lifecycle_id",
                 "generation",
                 "reused",
                 "reconnected"
               ],
               transport_failure_fields: [
                 "exception",
                 "reason_class",
                 "reason",
                 "phase",
                 "pre_visible_output",
                 "upstream_committed",
                 "terminal_seen",
                 "terminal_forwarded",
                 "text_frame_count",
                 "peer_close_code",
                 "peer_close_reason_present",
                 "peer_close_reason_bytes"
               ],
               upstream_committed: "monotonic_true",
               raw_frames_or_payloads: false
             }
    end

    test "pins health-neutral reconnect and two-node owner recovery" do
      feature = CompatibilityMatrix.by_slug!(:upstream_websocket_bridge)
      fixture = CompatibilityMatrix.fixture!(:upstream_websocket_bridge)

      assert feature.contract =~ "next explicit turn reconnects at generation plus one"
      assert feature.contract =~ "two-node owner forwarding, fencing, transfer, and takeover"

      assert fixture.recovery == %{
               failed_turn_automatic_replay: false,
               next_explicit_turn: "same_lifecycle_generation_plus_one",
               next_explicit_turn_reconnected: true,
               later_healthy_turn: "reuse_reconnected_generation"
             }

      assert fixture.health == %{
               terminal_delivery_timeout: "pooler_local_health_neutral",
               assignment_health_changed: false,
               quota_eligibility_changed: false,
               circuit_counters_changed: false
             }

      assert fixture.multi_node_owner == %{
               authority: "persisted_owner_lease",
               proxy_behavior: "forward_to_current_owner",
               fenced_messages: [
                 "stale_epoch",
                 "stale_lease_token",
                 "delayed_remote_completion",
                 "drained_owner"
               ],
               lease_transfer: "single_replacement_owner",
               takeover: "new_owner_lifecycle",
               physical_connection_invalidation: "same_owner_lifecycle_next_generation"
             }
    end

    test "keeps owner-retention and rolling-deploy contracts explicit" do
      feature = CompatibilityMatrix.by_slug!(:upstream_websocket_bridge)
      fixture = CompatibilityMatrix.fixture!(:upstream_websocket_bridge)

      assert feature.status == :supported
      assert feature.current == :owner_websocket_cache_bridge
      assert feature.routes == [%{method: :post, path: "/v1/responses"}]

      assert feature.owner_protocol == %{
               submission: "versioned_data_only",
               callback_construction: "owner_node_only",
               incompatible_remote_owner: "reject_before_owner_lookup_or_upstream_submission",
               native_result: "existing_owner_unavailable_error",
               previsible_bridge_result: "fail_closed_without_resubmission"
             }

      assert feature.observability == %{
               format_status: "bounded_lifecycle_and_boolean_projection",
               opaque_transient_inspection: true,
               payload_disclosure: false,
               authorization_disclosure: false
             }

      assert feature.contract =~ "websocket owner submission is versioned and data-only"
      assert feature.contract =~ "callbacks are built only on the owner node"
      assert feature.contract =~ "fails before owner lookup or upstream submission"
      assert feature.contract =~ "format_status/1 and opaque transient inspection"

      assert fixture.owner_retention == %{
               setting: "websocket_owner_idle_timeout_ms",
               default_ms: 1_800_000,
               min_ms: 60_000,
               max_ms: 3_600_000,
               starts_after: "final_downstream_detach_without_active_turn",
               capture: "node_local_at_new_or_recovered_owner_start",
               existing_owner_update: "retains_captured_value",
               previous_release_default_ms: 300_000
             }

      assert fixture.fallback.cache_locality == "heuristic_never_guarantee"

      assert fixture.accounting.upstream_websocket_connection == %{
               projection: "admin_attempt_detail_only",
               exact_fields: ["lifecycle_id", "generation", "reused", "reconnected"],
               lifecycle_id: "canonical_uuid_per_upstream_websocket_session_lifecycle",
               generation: "positive_successful_connection_ordinal_within_lifecycle",
               reused: "request_started_on_already_established_connection",
               reconnected: "request_retried_on_new_connection_after_pre_response_reuse_failure",
               omitted_for: [
                 "malformed_metadata",
                 "previous_release_owner",
                 "http_fallback",
                 "request_list",
                 "mcp"
               ]
             }

      assert fixture.rolling_deploy == %{
               native_attach_arity: 2,
               bridge_attach_arity: 3,
               old_owner_native_attach: "compatible_without_connection_metadata",
               old_owner_bridge_attach: "fail_closed_without_resubmission",
               owner_submission: %{
                 protocol: "versioned_data_only",
                 callback_construction: "owner_node_only",
                 incompatible_remote_owner: "reject_before_owner_lookup_or_upstream_submission",
                 native_result: "existing_owner_unavailable_error",
                 previsible_bridge_result: "fail_closed_without_resubmission"
               },
               operator_action: "none"
             }

      assert fixture.crash_hygiene == %{
               submit_task: "catch_all_scrubbed_atom_reasons",
               payload_in_crash_logs: false,
               authorization_in_crash_logs: false,
               format_status: "bounded_lifecycle_and_boolean_projection",
               opaque_transient_inspection: true
             }
    end
  end

  describe "native websocket continuation compatibility contract" do
    test "pins the generation guard's native retry signal and public exclusion" do
      feature = CompatibilityMatrix.by_slug!(:websocket_continuity)
      fixture = CompatibilityMatrix.fixture!(:websocket_turn)

      assert feature.contract =~ "native websocket continuation"
      assert feature.contract =~ "reused upstream connection"
      assert feature.contract =~ "exact previous_response_not_found client retry signal"
      assert feature.contract =~ "later explicit full request"
      assert feature.contract =~ "a Full continuation on a Lite-served context is sent"
      assert feature.contract =~ "public /v1 terminal masking and shape remain unchanged"

      assert fixture.native_continuation_generation_guard == %{
               scope: "native_backend_websocket_exact_previous_response_not_found",
               marked_continuation_connection_use: "reused_only",
               guarded_connection_uses: ["fresh", "reconnected"],
               guard: %{
                 upstream_payload_send: false,
                 client_error_code: "previous_response_not_found",
                 client_error_type: "invalid_request_error",
                 client_status: 400,
                 client_retry: "later_explicit_full_request_without_previous_response_id",
                 automatic_replay: false
               },
               public_v1: "generic_terminal_masking_and_shape_unchanged",
               diagnostic: %{
                 reason: "previous_response_generation_mismatch",
                 reason_class: "previous_response_generation_mismatch",
                 termination_source: "continuation_generation_guard",
                 raw_payloads_or_response_values: false
               },
               serving_mode_guard: %{
                 connection_use: "reused",
                 condition: "lite_continuation_after_a_full_served_last_completed_response_on_the_connection",
                 full_after_lite: "sent",
                 unknown_mode: "reuse_rule_only",
                 reason: "previous_response_serving_mode_mismatch"
               },
               provider_refusal: %{
                 upstream_message_class: "invalid_previous_response_id",
                 client_error_code: "previous_response_not_found",
                 attempt_rejection_error_code: "absent"
               },
               full_resend: "one_linked_successor_with_or_without_owner_forwarding"
             }
    end

    test "pins owner-authorized native compaction accounting and public exclusion" do
      feature = CompatibilityMatrix.by_slug!(:websocket_continuity)
      fixture = CompatibilityMatrix.fixture!(:websocket_turn)

      assert feature.contract =~ "share one semantic client turn"
      assert feature.contract =~ "three distinct accounting lifecycles"
      assert feature.contract =~ "first full-history compact uses the ordinary durable turn claim"
      assert feature.contract =~ "owner capability plus sealed runtime proof"
      assert feature.contract =~ "saved-reset probe or redeem activity"
      assert feature.contract =~ "public /v1 never inherits the native owner capability or proof"

      assert fixture.native_compaction_admission == %{
               semantic_sequence: ["anchor", "compact", "final"],
               first_compact: %{
                 authority: "ordinary_durable_turn_claim",
                 capability_required: false,
                 replay: "duplicate_turn_without_new_side_effects"
               },
               mid_turn_transitions: %{
                 compact: "owner_capability_plus_sealed_runtime_proof",
                 final: "owner_capability_plus_sealed_runtime_proof",
                 payload_shape_or_client_metadata_alone: "never_authoritative",
                 final_resume_claim: "durable_codex_turn_or_resume_claim_so_a_verified_resend_is_chained"
               },
               binding: [
                 "phase",
                 "semantic_turn",
                 "prepared_frame_control",
                 "owner_epoch_and_lease",
                 "serving_mode",
                 "physical_websocket_lifecycle_and_generation"
               ],
               legitimate_accounting: %{
                 distinct_correlations: 3,
                 requests: 3,
                 attempts: 3,
                 codex_turns: 3,
                 reservations: 3,
                 settlements: 3,
                 semantic_client_turns: 1,
                 websocket_lifecycles: 1,
                 websocket_generations: 1,
                 http_fallbacks: 0
               },
               rejected_frames: %{
                 new_rows: 0,
                 upstream_calls: 0,
                 saved_reset_probe_or_redeem: false,
                 hidden_replay_retry_or_fallback: false
               },
               public_v1: %{
                 inherits_owner_capability_or_proof: false,
                 replay_and_bridge_semantics: "unchanged",
                 relayed_bytes_and_terminal_shape: "unchanged"
               }
             }
    end

    test "pins native tool continuations as distinct request lifecycles inside one logical turn" do
      fixture = CompatibilityMatrix.fixture!(:websocket_turn)

      assert fixture.native_tool_continuation == %{
               logical_turn: %{
                 identity: "semantic_turn_key_and_turn_claim_key",
                 client_turns: 1
               },
               request_claim: %{
                 kind: "deterministic_continuation_claim",
                 separate_from_logical_turn_identity: true
               },
               accepted_semantic_continuation: %{
                 requests: 2,
                 attempts: 2,
                 codex_turns: 2,
                 settlements: 2,
                 sequences: [1, 2]
               },
               exact_replay: %{
                 status: 409,
                 new_request_attempt_codex_turn_or_settlement: false,
                 upstream_dispatch: false
               }
             }
    end

    test "pins released native metadata admission and metadata-only rejection boundaries" do
      fixture = CompatibilityMatrix.fixture!(:websocket_turn)

      assert fixture.released_native_metadata == %{
               request_kinds: [:turn, :prewarm, :compaction, :memory],
               canonical_envelope: %{
                 accepted_encodings: [:map, :json_string],
                 ordinary_and_prewarm: %{
                   optional: [:window_id, :context_window_id, :window_number],
                   explicit_null: "rejected",
                   compaction: "omitted_only"
                 },
                 compaction: %{
                   authority: "strict_complete_enum_map",
                   malformed: "pre_dispatch_rejected"
                 },
                 memory: %{
                   semantic_turn_identity: false,
                   ordinary_websocket_accounting_continuity_owner_or_compaction_lifecycle: false
                 }
               },
               prewarm: %{
                 admitted_without_compaction_authority: true
               },
               rejection_diagnostics: %{
                 vocabulary: :fixed,
                 metadata_only: true,
                 raw_metadata_values: false
               }
             }
    end
  end

  describe "image generation compatibility contract" do
    test "connects the documented Pool gate to the production routing schema" do
      feature = CompatibilityMatrix.by_slug!(:image_generation_permission)
      fixture = CompatibilityMatrix.fixture!(:image_generation_permission)

      assert feature.status == :supported
      assert feature.current == :pool_gated_image_generation_permission

      assert feature.routes == [
               %{method: :post, path: "/backend-api/codex/images/generations"},
               %{method: :post, path: "/backend-api/codex/images/edits"},
               %{method: :post, path: "/v1/images/generations"},
               %{method: :post, path: "/v1/images/edits"}
             ]

      setting = :allow_image_generation
      assert setting in RoutingSettings.__schema__(:fields)
      assert Map.fetch!(%RoutingSettings{}, setting) == true
      assert fixture.pool_gate.setting == Atom.to_string(setting)
      assert fixture.pool_gate.default_enabled == true
      assert fixture.pool_gate.disabled_behavior == "403_image_generation_disabled"

      assert fixture.enforcement == %{
               after: :runtime_authentication,
               before: [:request_parsing, :upstream_dispatch, :body_decompression]
             }
    end
  end

  test "audio permission contract covers both transcription routes and the persisted default" do
    feature = CompatibilityMatrix.by_slug!(:audio_transcription_permission)
    fixture = CompatibilityMatrix.fixture!(:audio_transcription_permission)
    assert feature.status == :supported
    assert feature.routes == [%{method: :post, path: "/backend-api/transcribe"}, %{method: :post, path: "/v1/audio/transcriptions"}]
    assert :allow_audio_transcription in RoutingSettings.__schema__(:fields)
    assert %RoutingSettings{}.allow_audio_transcription == true
    assert fixture.pool_gate == %{setting: "allow_audio_transcription", default_enabled: true, disabled_behavior: "403_audio_transcription_disabled"}
  end

  describe "runtime ingress firewall compatibility contract" do
    test "states the forwarded client IP, cold settings, revocation and denial telemetry policy the docs describe" do
      firewall = CompatibilityMatrix.fixture!(:firewall)

      assert %{default_source: :x_forwarded_for, default_proxy_depth: 0, positional_depth: %{range: 1..16, selected_entry: :nth_from_right}} = firewall.forwarded_client_ip
      assert %{status: 503} = firewall.cold_settings
      assert %{close_code: 1008} = firewall.revoked_websocket
      assert %{metric: "codex_pooler_ingress_firewall_denied_count"} = firewall.denial_telemetry
    end
  end

  test "only the provider-relative standalone search POST is supported" do
    feature = CompatibilityMatrix.by_slug!(:backend_alpha_search)
    assert feature.status == :supported
    assert feature.routes == [%{method: :post, path: "/backend-api/codex/alpha/search"}]
    assert %{auth: "required_bearer_api_key", route_class: "proxy_http", serving_modes: ["full", "lite"]} = CompatibilityMatrix.fixture!(:backend_alpha_search)
  end

  describe "pruned runtime compatibility contract" do
    test "does not carry removed control-plane or reset-credit feature rows" do
      refute :control_plane_surface in CompatibilityMatrix.feature_slugs()
      refute :backend_reset_credit_consume in CompatibilityMatrix.feature_slugs()
    end

    test "does not carry fixtures or supported routes for removed runtime surfaces" do
      refute Map.has_key?(CompatibilityMatrix.fixtures(), :control_plane_surface)
      refute Map.has_key?(CompatibilityMatrix.fixtures(), :backend_reset_credit_consume)

      matrix_routes =
        CompatibilityMatrix.features()
        |> Enum.flat_map(& &1.routes)
        |> Enum.map(&{&1.method, &1.path})
        |> MapSet.new()

      for route <- pruned_runtime_routes() do
        refute MapSet.member?(matrix_routes, route),
               "expected #{inspect(route)} to stay outside the supported compatibility matrix"
      end
    end
  end

  defp pruned_runtime_routes do
    [
      {:post, "/api/codex/rate-limit-reset-credits/consume"},
      {:post, "/wham/rate-limit-reset-credits/consume"},
      {:post, "/backend-api/wham/rate-limit-reset-credits/consume"},
      {:get, "/backend-api/codex/thread/goal/get"},
      {:post, "/backend-api/codex/thread/goal/get"},
      {:post, "/backend-api/codex/thread/goal/set"},
      {:post, "/backend-api/codex/thread/goal/clear"},
      {:post, "/backend-api/codex/analytics-events/events"},
      {:post, "/backend-api/codex/memories/trace_summarize"},
      {:post, "/backend-api/codex/realtime/calls"},
      {:post, "/backend-api/codex/safety/arc"},
      {:get, "/backend-api/codex/agent-identities/jwks"},
      {:get, "/backend-api/wham/agent-identities/jwks"}
    ]
  end

  defp native_websocket_compaction_bridge_contract do
    %{
      client_routes: [
        "/backend-api/codex/responses",
        "/backend-api/codex/v1/responses"
      ],
      admission: %{
        outer_route_class: "proxy_websocket",
        nested_route_class: "proxy_compact",
        nested_timing: "after_coercion_before_compact_execution"
      },
      canonical_identity: %{
        upstream_endpoint: "/backend-api/codex/responses",
        accounting_endpoint: "/backend-api/codex/responses/compact",
        transport_contracts: %{
          incremental_websocket: %{
            input_mode: "nonblank_top_level_previous_response_id",
            request_transport: "websocket",
            attempt_transport: "websocket",
            connection: "current_live_matching_generation_reused_only",
            delivery: "collect_compaction_before_validation_settlement_and_adapter",
            retry_or_fallback: false
          },
          full_history_http: %{
            input_mode: "no_top_level_previous_response_id",
            request_transport: "http_compact_json",
            attempt_transport: "http_compact_json"
          }
        }
      },
      result_transports: %{
        trigger: "responses_sse_independent_of_client_metadata"
      },
      turn_state: %{
        source: "client_metadata.x-codex-turn-state_or_upgrade_header",
        forwarded_header: "x-codex-turn-state",
        persistence: "hashed_alias_only"
      },
      native_frames: ["response.output_item.done", "response.completed"],
      pending_control: %{
        event: %{"type" => "codex.compaction.pending"},
        interval_ms: 15_000,
        applicability: "native_collected_websocket_full_and_lite",
        authority: "fresh_live_receive_loop_challenge_through_current_owner",
        meaning: "admitted_compaction_awaiting_result",
        extends_upstream_deadline: false,
        response_output_or_receipt: false
      },
      collected_result: %{
        source: "collect_delivery_accumulator_not_diagnostic_retention",
        max_bytes: 8_388_608,
        diagnostic_retention_bytes: 65_536,
        overflow_reason: "compaction_result_too_large"
      },
      errors: %{
        malformed_trigger: "pre_dispatch_invalid_request",
        compact_saturation: "server_is_overloaded",
        invalid_result: "invalid_compaction_response",
        oversized_result: "invalid_compaction_response",
        provider_terminal: "canonical_provider_terminal",
        provider_usage_limit: %{
          delivery: "single_dispatch_result_message",
          native: %{
            capacity: "usage_limit_capacity_before_connection_pin_every_partition",
            seat_can_serve_or_return_unknown: "retryable_503_pinned_continuation_unavailable",
            every_seat_exhausted: "pool_usage_limit_terminal_earliest_return",
            client_resend: "409_duplicate_turn_before_dispatch",
            client_fallback: "https_compaction_routed_over_every_partition"
          },
          public: "anchor_account_usage_limit_429_with_retry_after",
          recorded_status: 429
        }
      },
      socket_reuse: "ordinary_follow_up_same_downstream_socket",
      collector_retry: "one_client_full_history_successor_when_codex_retryable",
      diagnostic: %{
        request_metadata: "compaction_bridge",
        applied: true,
        result_transport: ["buffered", "sse"],
        raw_payload_or_frame: false
      }
    }
  end

  defp public_compaction_transport_contracts do
    %{
      incremental_websocket: %{
        surface: "responses_websocket",
        input_mode: "nonblank_top_level_previous_response_id",
        request_transport: "websocket",
        attempt_transport: "websocket",
        connection: "current_live_matching_generation_reused_only",
        delivery: "collect_compaction_before_validation_settlement_and_adapter",
        retry_or_fallback: false
      },
      full_history_http: %{
        surfaces: ["http_json", "http_sse", "responses_websocket"],
        input_mode: "no_top_level_previous_response_id",
        request_transport: "http_compact_json",
        attempt_transport: "http_compact_json"
      }
    }
  end

  defp function_call_output_contract do
    %{
      paired: %{
        call_id: "required_nonblank_string",
        output: "required",
        name: ["omitted", "null", "nonblank_string"],
        namespace: ["omitted", "null", "nonblank_string"],
        legacy_result: "accepted"
      },
      standalone: %{
        call_id: ["omitted", "null"],
        name: "required_nonblank_string",
        namespace: ["omitted", "null", "nonblank_string"],
        output: "required",
        legacy_result: "rejected"
      },
      classifier_debug_privacy: %{
        classifier: "exact_named_function_call_output_only",
        collected_call_id: "nil_without_synthetic_identifier",
        debug_summary: "metadata_only",
        raw_output_name_anchor_or_request_body: "not_stored"
      },
      caller: %{
        types: ["direct", "program"],
        program_requires: ["caller_id"],
        direct_forbids: ["caller_id"]
      }
    }
  end

  defp responses_allowed_tools_routes do
    [
      %{method: :post, path: "/v1/responses"},
      %{method: :get, path: "/v1/responses", transport: "websocket"}
    ]
  end

  defp responses_allowed_tools_summary do
    "direct public Responses HTTP and websocket response.create accept an exact type=allowed_tools choice only in Full mode, with mode auto or required and a nonempty ordered tools list; named function and custom entries must resolve to undeferred direct top-level same-kind declarations, while type-only web_search and image_generation entries require a declared top-level tool of the same type; order and duplicates are forwarded unchanged after only the existing tool-definition schema lowering; malformed or undeclared Full choices fail before admission or accounting, valid Lite choices create one rejected Request without Attempts or Ledger rows, top-level MCP declarations retain the tools error while MCP allow-list members use the tool_choice error, and Chat, native backend Responses, namespaces, additional_tools, deferred tools, aliases, unsupported entries, Realtime, and broad OpenAI tool parity remain excluded"
  end

  defp responses_allowed_tools_contract do
    %{
      scope: "direct_public_responses_only",
      transports: ["http", "websocket_response_create"],
      root: %{
        exact_keys: ["type", "mode", "tools"],
        type: "allowed_tools",
        modes: ["auto", "required"],
        tools: "nonempty_list"
      },
      entries: %{
        direct_named: %{
          types: ["function", "custom"],
          exact_keys: ["type", "name"],
          name: "nonblank_string",
          declaration_scope: "direct_top_level_tools_only",
          resolution: "same_kind_and_exact_name",
          defer_loading: ["absent", false]
        },
        built_in: %{
          types: ["web_search", "image_generation"],
          exact_keys: ["type"],
          declaration_scope: "top_level_tools_only",
          resolution: "at_least_one_same_type_declaration",
          multiple_same_type_declarations: "accepted"
        }
      },
      preservation: %{
        entry_order: "caller_order_unchanged",
        duplicate_entries: "preserved",
        full_mode_forwarding: "structurally_identical_tool_choice"
      },
      definition_normalization: %{
        existing_non_strict_function_schema_lowering: "unchanged",
        additional_tool_definition_rewrite: false,
        tool_choice_rewrite: false
      },
      errors: %{
        full_malformed_or_undeclared: %{
          status: 400,
          code: "invalid_request",
          message: "tool_choice shape is not translatable",
          param: "tool_choice"
        },
        lite_valid: %{
          status: 400,
          code: "unsupported_parameter",
          message: "Unsupported parameter: tool_choice",
          param: "tool_choice"
        },
        mcp_split: %{
          top_level_declaration: %{
            status: 400,
            code: "invalid_request",
            message: "remote MCP tools are not supported",
            param: "tools"
          },
          allowed_tools_member: %{
            status: 400,
            code: "invalid_request",
            message: "tool_choice shape is not translatable",
            param: "tool_choice"
          }
        }
      },
      lifecycle: %{
        full_malformed: %{
          phase: "pre_admission",
          request_rows: 0,
          attempt_rows: 0,
          ledger_rows: 0,
          upstream_dispatch: false
        },
        lite_valid: %{
          phase: "post_admission_mode_rejection",
          request_status: "rejected",
          request_rows: 1,
          attempt_rows: 0,
          ledger_rows: 0,
          upstream_dispatch: false
        }
      },
      exclusions: [
        "chat_completions",
        "native_backend_responses",
        "namespace_children",
        "input_additional_tools",
        "deferred_direct_function_or_custom",
        "unknown_or_cross_kind_names",
        "extra_root_or_entry_keys",
        "entry_aliases",
        "unsupported_or_mcp_entry_types",
        "realtime",
        "broad_openai_tool_parity"
      ],
      provider_availability: "selected_model_and_account_dependent",
      privacy: "schema_shape_only"
    }
  end
end
