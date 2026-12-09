defmodule CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.ReceiveState.Delivery do
  @moduledoc false

  defstruct mode: :relay, effective_serving_mode: nil

  @type t :: %__MODULE__{
          mode: CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request.delivery_mode(),
          effective_serving_mode: CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request.effective_serving_mode()
        }
end

defmodule CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.ReceiveState do
  @moduledoc false

  alias __MODULE__.Delivery
  alias CodexPooler.Gateway.Runtime.Finalization.ResponseUsage
  alias CodexPooler.Gateway.Runtime.Streaming.ModelDeclarationObserver
  alias CodexPooler.Gateway.Transports.NativeCodexResponseControl.TurnSnapshot
  alias CodexPooler.Gateway.Transports.Streaming.CollectedBody
  alias CodexPooler.Gateway.Transports.Streaming.RetainedBody

  # The receive state mirrors the finite websocket protocol phases; adding the
  # client-retry observation keeps one request-local accumulator and avoids SQL.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :writer,
    :timeouts,
    :receive_deadline_ms,
    :compaction_pending_observer,
    :compaction_pending_next_ms,
    :compaction_pending_authority_ms,
    :compaction_pending_sent_ms,
    :compaction_pending_token,
    :message_mapper,
    :frame_observer,
    :native_codex_response_control,
    :response_id,
    :response_usage,
    :served_model,
    :terminal_upstream_error_code,
    :terminal_upstream_error_param,
    :compaction_audio_error_kind,
    :termination_source,
    :transport_signal,
    :connection_use,
    :connection_request_bucket,
    :connection_age_bucket,
    :connection_idle_bucket,
    :request_caller_pid,
    :request_caller_monitor,
    :request_id,
    :attempt_id,
    :native_client_retry_observation,
    :public_tool_completion,
    :public_tool_completion_reason,
    :native_response_steering,
    :provider_credits_admission,
    :native_lane_peer_close,
    compaction_pending_sequence: 0,
    compaction_pending_ack_sequence: 0,
    steering_targets: [],
    accepted_steer_ids: MapSet.new(),
    steering_requested?: false,
    steering_accepted?: false,
    native_lane_error?: false,
    steering_successor?: false,
    delivery: %Delivery{},
    model_observer: nil,
    assignment_advertised?: false,
    native_metadata_emitted?: false,
    downstream_output_started?: false,
    quota_progress_observed?: false,
    terminal_seen?: false,
    provider_refusal?: false,
    request_local_terminal?: false,
    last_upstream_event_type: "none",
    last_upstream_event_class: "none",
    terminal_candidate_seen?: false,
    terminal_candidate_type: nil,
    terminal_candidate_class: nil,
    terminal_candidate_rejection: nil,
    text_frame_count: 0,
    body: {[], 0, false},
    collected_body: :disabled,
    websocket_frame_headers: %{},
    peer_close_metadata: %{},
    upgrade_frames: []
  ]

  @type t :: %__MODULE__{
          writer: CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request.writer(),
          timeouts: map(),
          receive_deadline_ms: integer() | nil,
          compaction_pending_observer: CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request.compaction_pending_observer(),
          compaction_pending_next_ms: integer() | nil,
          compaction_pending_authority_ms: integer() | nil,
          compaction_pending_sent_ms: integer() | nil,
          compaction_pending_token: reference() | nil,
          compaction_pending_sequence: non_neg_integer(),
          compaction_pending_ack_sequence: non_neg_integer(),
          message_mapper: CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.message_mapper(),
          frame_observer: CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request.frame_observer(),
          native_codex_response_control: TurnSnapshot.t() | nil,
          delivery: Delivery.t(),
          response_id: String.t() | nil,
          response_usage: ResponseUsage.usage() | nil,
          served_model: String.t() | nil,
          model_observer: ModelDeclarationObserver.t() | nil,
          terminal_upstream_error_code: String.t() | nil,
          compaction_audio_error_kind: CodexPooler.Gateway.Transports.Streaming.StreamProtocol.CompactionAudioError.kind() | nil,
          terminal_upstream_error_param: String.t() | nil,
          termination_source: atom() | nil,
          transport_signal: atom() | nil,
          connection_use: atom() | nil,
          connection_request_bucket: atom() | nil,
          connection_age_bucket: atom() | nil,
          connection_idle_bucket: atom() | nil,
          request_caller_pid: pid() | nil,
          request_caller_monitor: reference() | nil,
          request_id: Ecto.UUID.t() | nil,
          attempt_id: Ecto.UUID.t() | nil,
          native_client_retry_observation: CodexPooler.Accounting.ClientRetry.Observation.t() | nil,
          public_tool_completion: CodexPooler.Gateway.Transports.Streaming.StreamProtocol.PublicResponsesToolCompletion.state() | nil,
          public_tool_completion_reason: CodexPooler.Gateway.Transports.Streaming.StreamProtocol.PublicResponsesToolCompletion.reason() | nil,
          native_response_steering: pid() | nil,
          provider_credits_admission: CodexPooler.Gateway.Transports.ProviderCreditsAdmission.Receipt.t() | nil,
          native_lane_peer_close: {integer() | nil, binary() | nil} | nil,
          steering_targets: [String.t()],
          accepted_steer_ids: MapSet.t(String.t()),
          steering_requested?: boolean(),
          steering_accepted?: boolean(),
          native_lane_error?: boolean(),
          steering_successor?: boolean(),
          assignment_advertised?: boolean(),
          native_metadata_emitted?: boolean(),
          downstream_output_started?: boolean(),
          quota_progress_observed?: boolean(),
          terminal_seen?: boolean(),
          provider_refusal?: boolean(),
          request_local_terminal?: boolean(),
          last_upstream_event_type: String.t(),
          last_upstream_event_class: String.t(),
          terminal_candidate_seen?: boolean(),
          terminal_candidate_type: String.t() | nil,
          terminal_candidate_class: String.t() | nil,
          terminal_candidate_rejection: String.t() | nil,
          text_frame_count: non_neg_integer(),
          websocket_frame_headers: %{optional(String.t()) => String.t()},
          peer_close_metadata: CodexPooler.Gateway.Transports.TransportFailureReason.transport_failure_metadata(),
          upgrade_frames: [{:text, binary()}],
          body: RetainedBody.t(),
          collected_body: CollectedBody.t()
        }
end
