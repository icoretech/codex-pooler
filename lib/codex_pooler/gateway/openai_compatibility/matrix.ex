defmodule CodexPooler.Gateway.OpenAICompatibility.Matrix do
  @moduledoc false

  @fields %{
    responses: ~w(access_programs background background_options client_metadata context_management conversation image include input instructions max_output_tokens max_tool_calls metadata model moderation parallel_tool_calls previous_response_id prompt prompt_cache_key prompt_cache_options prompt_cache_retention reasoning safety_identifier service_tier store stream stream_options temperature text tool_choice tools top_logprobs top_p truncation user),
    chat: ~w(audio frequency_penalty function_call functions include input instructions logit_bias logprobs max_completion_tokens max_tokens messages metadata modalities model moderation n parallel_tool_calls prediction presence_penalty prompt_cache_key prompt_cache_options prompt_cache_retention reasoning reasoning_effort response_format safety_identifier seed service_tier stop store stream stream_options temperature text tool_choice tools top_logprobs top_p user verbosity web_search_options),
    files: ~w(file purpose),
    audio: ~w(file model prompt response_format keywords languages),
    images: ~w(model prompt size quality background input_fidelity n image image[] images mask response_format output_format user)
  }

  @forwarded_fields %{
    responses: ~w(access_programs client_metadata include input instructions max_output_tokens metadata model moderation parallel_tool_calls previous_response_id prompt_cache_key prompt_cache_options prompt_cache_retention reasoning safety_identifier service_tier store stream stream_options temperature text tool_choice tools top_p),
    chat: []
  }

  # Fields the OpenAI SDKs type as nullable whose null this adapter would
  # otherwise refuse. Nullable fields it already accepts as null keep their own
  # handling: an explicit null `instructions`, for example, is preserved.
  @null_as_absent_fields %{
    responses: ~w(background context_management conversation max_output_tokens max_tool_calls moderation previous_response_id prompt reasoning service_tier storage_routing stream_options top_logprobs truncation),
    chat: ~w(audio frequency_penalty logit_bias logprobs max_completion_tokens max_tokens modalities moderation n prediction presence_penalty reasoning_effort seed service_tier stop stream_options top_logprobs verbosity)
  }

  @spec responses_reasoning_fields() :: [String.t()]
  def responses_reasoning_fields, do: ~w(effort summary context)

  @spec supported_fields(atom()) :: [String.t()]
  def supported_fields(adapter), do: Map.fetch!(@fields, adapter)

  @spec forwarded_fields(atom()) :: [String.t()]
  def forwarded_fields(adapter), do: Map.fetch!(@forwarded_fields, adapter)

  @spec null_as_absent_fields(atom()) :: [String.t()]
  def null_as_absent_fields(adapter), do: Map.fetch!(@null_as_absent_fields, adapter)

  @spec supported_field_matrix() :: %{atom() => [String.t()]}
  def supported_field_matrix, do: @fields
end
