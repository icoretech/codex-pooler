defmodule CodexPoolerWeb.Runtime.BackendCodexWebsocketNativeCompactionPendingTest do
  use CodexPoolerWeb.ConnCase, async: false

  alias CodexPoolerWeb.Runtime.NativeCompactionPendingScenario

  @moduletag capture_log: true

  for mode <- ["full", "lite"], topology <- [:direct, :local], form <- [:anchored, :full_history] do
    @tag pending_topology: topology, pending_mode: mode, pending_form: form
    @tag slow: "held native compact exceeds the client's text-only idle watchdog"
    test "#{mode} #{topology} #{form}: pending text preserves one compact and its same-socket continuation" do
      assert :ok = NativeCompactionPendingScenario.run!(unquote(mode), unquote(topology), unquote(form))
    end
  end

  for topology <- [:direct, :local], outcome <- [:timeout, :client_close, :frozen_source, :drain] do
    @tag pending_negative: true, slow: "observe the actual receive timeout, frozen source watchdog, or drain settlement"
    test "#{topology}: pending controls stop at #{outcome}" do
      assert :ok = NativeCompactionPendingScenario.run!("full", unquote(topology), :anchored, outcome: unquote(outcome))
    end
  end

  for mode <- ["full", "lite"], topology <- [:direct, :local] do
    @tag pending_negative: true, slow: "the actual 4 s receive timeout preserves full-history compaction's acknowledgement and accounting"
    test "#{mode} #{topology} full_history: pending controls preserve the source timeout classification" do
      assert :ok = NativeCompactionPendingScenario.run!(unquote(mode), unquote(topology), :full_history, outcome: :timeout)
    end
  end

  @tag :pending_barrier_regression
  @tag slow: "the compact test client must answer real Pings while the source barrier notification is delayed beyond the 2 s downstream idle deadline"
  test "the local compact client receives its source timeout while waiting for a delayed barrier" do
    assert :ok = NativeCompactionPendingScenario.run!("full", :local, :full_history, outcome: :timeout, barrier_delay_ms: 2_500)
  end

  @tag slow: "the actual downstream idle deadline closes a client that ignores pending-control Pings"
  test "pending text does not renew the server idle deadline without a client Pong" do
    assert :ok = NativeCompactionPendingScenario.run!("full", :direct, :anchored, outcome: :ignore_pong, barrier_delay_ms: 2_500)
  end
end
