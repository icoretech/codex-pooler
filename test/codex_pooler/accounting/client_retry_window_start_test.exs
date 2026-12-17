defmodule CodexPooler.Accounting.ClientRetryWindowStartTest do
  # Where the client-retry window of a predecessor starts (findings#232 row
  # 232-261): at its completion, or, when its final attempt's delivery receipt
  # names a failed downstream write, at that failure, bounded by the completion
  # and by two minutes after it or the database's now. A client that stops
  # reading is noticed only by the 30 s send timeout, so a window from the
  # completion refused every resend of a turn the receipt proves undelivered.
  use ExUnit.Case, async: true

  alias CodexPooler.Accounting.{Attempt, ClientRetry, Request}

  @completed_at ~U[2026-09-23 10:00:00.000000Z]
  @now ~U[2026-09-23 10:01:00.000000Z]

  test "a predecessor without a write failure keeps its completion" do
    assert ClientRetry.retry_window_start(request(), nil, @now) == @completed_at
    assert ClientRetry.retry_window_start(request(), %Attempt{response_metadata: nil}, @now) == @completed_at
    assert ClientRetry.retry_window_start(request(), attempt(%{"outcome" => "delivered", "terminal_class" => "response.completed"}), @now) == @completed_at
    assert ClientRetry.retry_window_start(request(), attempt(%{"outcome" => "aborted", "write_failure" => "timeout"}), @now) == @completed_at
  end

  test "a websocket overload gives the client a fixed window after the provider deadline" do
    {request, attempt} = overload()
    deadline = DateTime.add(@completed_at, 302, :second)
    assert ClientRetry.retry_window_start(request, attempt, @now) == @completed_at
    assert ClientRetry.retry_window_start(request, attempt, deadline) == deadline
    assert ClientRetry.retry_window_start(request, attempt, DateTime.add(deadline, 31, :second)) == deadline

    {request, attempt} = overload("Wed, 23 Sep 2026 10:05:02 GMT")
    assert DateTime.compare(ClientRetry.retry_window_start(request, attempt, deadline), deadline) == :eq
  end

  test "invalid, unavailable and unrelated advice never lengthens the retry window" do
    now = DateTime.add(@completed_at, 305, :second)

    for hint <- [nil, "", "invalid", "302.5", "-302", "18446744073709551615", "Wed, 23 Sep 2026 09:59:59 GMT"] do
      {request, attempt} = overload(hint)
      assert ClientRetry.retry_window_start(request, attempt, now) == @completed_at
    end

    {request, attempt} = overload()

    for changed <- [%{attempt | request_id: Ecto.UUID.generate()}, %{attempt | replay_generation: 1}, %{attempt | status: "succeeded"}, %{attempt | network_error_code: "server_error"}, %{attempt | transport: "http_sse"}, %{attempt | response_metadata: %{}}] do
      assert ClientRetry.retry_window_start(request, changed, now) == @completed_at
    end

    for changed <- [%{request | status: "succeeded"}, %{request | last_error_code: "server_error"}, %{request | transport: "http_sse"}, %{request | endpoint: "/backend-api/codex/responses/compact"}] do
      assert ClientRetry.retry_window_start(changed, attempt, now) == @completed_at
    end
  end

  defp overload(hint \\ "302") do
    id = Ecto.UUID.generate()
    request = %Request{id: id, endpoint: "/backend-api/codex/responses", transport: "websocket", status: "failed", last_error_code: "server_is_overloaded", completed_at: @completed_at}
    attempt = %Attempt{request_id: id, status: "failed", transport: "websocket", network_error_code: "server_is_overloaded", replay_generation: 0, completed_at: @completed_at, response_metadata: %{"websocket_frame_headers" => %{"retry-after" => hint}}}
    {request, attempt}
  end

  test "a write failure after the completion starts the window" do
    receipt = %{"outcome" => "aborted", "write_failure" => "timeout", "write_failed_at" => "2026-09-23T10:00:31.250Z"}
    assert ClientRetry.retry_window_start(request(), attempt(receipt), @now) == ~U[2026-09-23 10:00:31.250Z]

    for failure <- ~w(closed other) do
      receipt = %{receipt | "write_failure" => failure}
      assert ClientRetry.retry_window_start(request(), attempt(receipt), @now) == ~U[2026-09-23 10:00:31.250Z]
    end
  end

  test "the failure moves the start only between the completion and two minutes after it or now" do
    earlier = %{"write_failure" => "timeout", "write_failed_at" => "2026-09-23T09:59:50Z"}
    assert ClientRetry.retry_window_start(request(), attempt(earlier), @now) == @completed_at

    late = %{"write_failure" => "timeout", "write_failed_at" => "2026-09-23T10:05:00Z"}
    assert ClientRetry.retry_window_start(request(), attempt(late), ~U[2026-09-23 10:05:10Z]) == ~U[2026-09-23 10:02:00.000000Z]

    ahead_of_now = %{"write_failure" => "timeout", "write_failed_at" => "2026-09-23T10:01:05Z"}
    assert ClientRetry.retry_window_start(request(), attempt(ahead_of_now), @now) == @now

    # A database clock behind the completion keeps the completion, which is
    # refused as before.
    assert ClientRetry.retry_window_start(request(), attempt(ahead_of_now), ~U[2026-09-23 09:59:00Z]) == @completed_at
  end

  test "a failure time outside the receipt's shape is ignored" do
    for receipt <- [
          %{"write_failure" => "synthetic", "write_failed_at" => "2026-09-23T10:00:31Z"},
          %{"write_failure" => "timeout", "write_failed_at" => "2026-09-23T12:00:31+02:00"},
          %{"write_failure" => "timeout", "write_failed_at" => "not a time"},
          %{"write_failure" => "timeout", "write_failed_at" => 1_790_000_000},
          %{"write_failure" => "timeout", "write_failed_at" => String.duplicate("9", 65)}
        ] do
      assert ClientRetry.retry_window_start(request(), attempt(receipt), @now) == @completed_at
    end
  end

  test "a predecessor that has not completed has no window" do
    assert ClientRetry.retry_window_start(%Request{completed_at: nil}, attempt(%{"write_failure" => "timeout", "write_failed_at" => "2026-09-23T10:00:31Z"}), @now) == nil
  end

  defp request, do: %Request{completed_at: @completed_at}
  defp attempt(receipt), do: %Attempt{response_metadata: %{"downstream_delivery" => receipt}}
end
