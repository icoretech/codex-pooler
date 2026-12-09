defmodule CodexPooler.Gateway.Transports.Streaming.StreamProtocol.CompactionAudioErrorTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol.CompactionAudioError

  @combined %{"code" => "audio_too_large", "message" => "The combined audio input is too large."}
  @recording %{"code" => "audio_too_large", "message" => "The audio input is too large."}

  test "each terminal reads its own error object and requires its explicit code" do
    conflicting = %{"response" => %{"error" => @recording}, "error" => @combined}
    assert CompactionAudioError.classify(Map.put(conflicting, "type", "response.failed")) == :recording_too_large
    assert CompactionAudioError.classify(Map.put(conflicting, "type", "error")) == :combined_too_large

    for other_error <- [Map.put(Map.delete(@combined, "code"), "type", "audio_too_large"), Map.put(@combined, "code", "audio_too_large "), %{"code" => "audio_too_large"}] do
      refute CompactionAudioError.classify(%{"type" => "response.failed", "response" => %{"error" => other_error}, "error" => @combined})
    end
  end

  test "wrapped audio errors accept an absent status or an unambiguous bad request" do
    event = %{"type" => "error", "error" => @combined}

    for status <- [%{}, %{"status" => 400}, %{"status_code" => 400}] do
      assert CompactionAudioError.classify(Map.merge(event, status)) == :combined_too_large
    end

    for status <- [%{"status" => 500}, %{"status_code" => 403}, %{"status" => "400"}, %{"status" => 400, "status_code" => 500}] do
      refute CompactionAudioError.classify(Map.merge(event, status))
    end
  end

  test "measured recording limits require a complete supported message and finite positive numbers" do
    kind = fn message -> CompactionAudioError.classify(%{"type" => "error", "error" => %{@combined | "message" => message}}) end
    assert kind.("Audio duration +.5 exceeds maximum duration of .1.") == :recording_too_long
    assert kind.("Audio must be less than 1.e2 MB in size.") == :recording_too_large

    for message <- [
          "Audio duration 20 exceeds maximum duration of 20.",
          "Audio duration 18 exceeds maximum duration of 20.",
          "Audio duration 21 exceeds maximum duration of 20",
          "Audio duration unknown exceeds maximum duration of 20.",
          "Audio duration 21 exceeds maximum duration of 0.",
          "Audio duration 1e9999 exceeds maximum duration of 20.",
          "Audio must be less than -1 MB in size.",
          "Audio must be less than NaN MB in size.",
          "Audio must be less than 10 MB in size. trailing text"
        ] do
      refute kind.(message)
    end
  end
end
