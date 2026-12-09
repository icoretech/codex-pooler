defmodule CodexPooler.Gateway.Transports.Streaming.StreamProtocol.CompactionAudioError do
  @moduledoc false

  @type kind :: :combined_too_large | :recording_too_large | :recording_too_long

  @messages %{
    combined_too_large: "The combined audio input is too large.",
    recording_too_large: "The audio input is too large.",
    recording_too_long: "The audio input is too long."
  }
  @kinds Map.new(@messages, fn {kind, message} -> {message, kind} end)
  @generic_message "upstream rejected the compact request"

  # Codex uses the original error object to decide whether it may trim audio
  # history. Normalization can derive the code from a type or fill in a message
  # from a different object, so take this evidence before normalizing the frame.
  @spec classify(map()) :: kind() | nil
  def classify(%{"type" => "response.failed", "response" => %{"error" => error}}), do: audio_kind(error)

  # Wrapped errors accept either spelling of the HTTP status. Conflicting
  # carriers cannot establish which rejection the client received.
  def classify(%{"type" => "error", "status" => _, "status_code" => _}), do: nil

  def classify(%{"type" => "error", "error" => error} = frame) do
    if Map.get(frame, "status", frame["status_code"]) in [nil, 400], do: audio_kind(error)
  end

  def classify(_frame), do: nil

  defp audio_kind(%{"code" => "audio_too_large", "message" => message}) when is_binary(message) do
    message = String.trim(message)
    Map.get(@kinds, message) || measured_recording_kind(message)
  end

  defp audio_kind(_error), do: nil

  # Measured recording errors have the same client meaning as the fixed
  # recording messages. Only the kind crosses the owner boundary.
  defp measured_recording_kind("Audio duration " <> rest) do
    with [duration, limit] <- Regex.run(~r/\A(\S+) exceeds maximum duration of (\S+)\.\z/, rest, capture: :all_but_first),
         {:ok, seconds} <- positive_number(duration),
         {:ok, maximum} <- positive_number(limit),
         true <- seconds > maximum do
      :recording_too_long
    else
      _unrecognized -> nil
    end
  end

  defp measured_recording_kind("Audio must be less than " <> rest) do
    with [limit, ""] <- String.split(rest, " MB in size.", parts: 2),
         {:ok, _maximum} <- positive_number(limit) do
      :recording_too_large
    else
      _unrecognized -> nil
    end
  end

  defp measured_recording_kind(_message), do: nil

  # Rust accepts a leading or trailing decimal point (e.g. .5 and 1.e3).
  defp positive_number(text) when byte_size(text) <= 128 do
    normalized = text |> String.replace_prefix("+.", "+0.") |> String.replace_prefix(".", "0.") |> String.replace(~r/\.(?=[eE]|\z)/, ".0")

    case Float.parse(normalized) do
      {value, ""} when value > 0 -> {:ok, value}
      _invalid -> :error
    end
  end

  defp positive_number(_oversized), do: :error

  @spec message(String.t(), kind() | nil) :: String.t()
  def message("audio_too_large", kind), do: Map.get(@messages, kind, @generic_message)
  def message(_code, _kind), do: @generic_message
end
