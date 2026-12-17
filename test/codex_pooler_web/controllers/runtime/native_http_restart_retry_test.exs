defmodule CodexPoolerWeb.Runtime.NativeHttpRestartRetryTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import CodexPoolerWeb.Runtime.BackendCodexTestSupport
  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport, only: [model_serving_scope: 0, set_model_serving_mode!: 3]

  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request, RequestClientRetryLink}
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.Persistence.CodexTurn
  alias CodexPooler.Platform.{ExecutionIdentity, InstancePresence}
  alias CodexPooler.Platform.InstancePresence.Identity
  alias CodexPooler.Repo

  @moduletag capture_log: true

  for {mode, arm} <- [{"full", :tool_continuation}, {"lite", :tool_continuation}, {"full", :opening}, {"lite", :steered_continuation}] do
    test "an identical #{mode} HTTP #{arm} retry recovers an interrupted executor only after its slot restarts", %{conn: conn} do
      check_restart(conn, unquote(mode), unquote(arm))
    end
  end

  test "a restart after admission recovery preserves the validated incoming link", %{conn: conn} do
    check_restart(conn, "lite", :tool_continuation, true)
  end

  defp check_restart(conn, mode, arm, admission_failure? \\ false) do
    gate = make_ref()
    blocked = FakeUpstream.gated_sse_headers([], notify: self(), release_ref: gate)
    prefix = if arm == :steered_continuation, do: [stream_success_sse()], else: []
    upstream = start_upstream(FakeUpstream.strict_sequence(prefix ++ [blocked, stream_success_sse(), stream_success_sse()]))
    setup = gateway_setup(upstream)
    set_model_serving_mode!(model_serving_scope(), setup, mode)
    thread = Ecto.UUID.generate()
    if arm == :steered_continuation, do: assert(response(post_turn(conn, setup, thread, mode, :opening), 200))
    retry = fn -> post_turn(conn, setup, thread, mode, arm) end

    if admission_failure?, do: lose_admission_acknowledgement(setup, retry)
    executor = start_supervised!({Task, retry})
    monitor = Process.monitor(executor)
    assert_receive {:fake_upstream_gate, :before_headers, handler, ^gate}, 15_000
    rows = requests(setup)
    assert length(rows) == length(prefix) + if(admission_failure?, do: 2, else: 1)
    request = List.last(rows)

    if admission_failure? do
      [admission, _] = rows
      assert admission.last_error_code == "admission_execution_recovered"
      assert Repo.get_by!(RequestClientRetryLink, predecessor_request_id: admission.id).successor_request_id == request.id
    end

    assert request.request_metadata["native_http_claim_arm"] == Atom.to_string(arm)
    attempt = Repo.get_by!(Attempt, request_id: request.id)
    assert attempt.owner_process_id == List.to_string(:erlang.pid_to_list(executor))
    assert ExecutionIdentity.status(attempt) == :alive
    Process.exit(executor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^executor, :killed}, 15_000
    send(handler, {:fake_upstream_release_gate, gate})
    assert ExecutionIdentity.status(attempt) == :dead

    # Model the two incarnations seen by a surviving replica. Keep the actual
    # execution id and PID, but make the killed VM unreachable from this node.
    old = Identity.new("app@old", Ecto.UUID.generate())
    slot = Ecto.UUID.generate() <> "/app"
    {1, _} = Repo.update_all(from(a in Attempt, where: a.id == ^attempt.id), set: [owner_instance_id: old.node_name, owner_instance_boot_id: old.boot_id])
    assert ExecutionIdentity.status(Repo.reload!(attempt)) == :unknown
    {:ok, _} = InstancePresence.record_heartbeat()
    record_slot(old, slot, DateTime.add(attempt.started_at, -1, :second))
    record_slot(Identity.new(old.node_name, Ecto.UUID.generate()), "another-slot", InstancePresence.database_now())
    assert %{"error" => %{"code" => "duplicate_turn"}} = json_response(retry.(), 409)
    assert Repo.reload!(attempt).status == "in_progress"
    assert FakeUpstream.count(upstream) == length(prefix) + 1

    record_slot(Identity.new("app@new", Ecto.UUID.generate()), slot, InstancePresence.database_now())
    refute InstancePresence.absent?(old, InstancePresence.database_now())
    assert_recovery_guards(request, attempt, retry)
    assert response(retry.(), 200) =~ "response.completed"
    assert [original, successor] = Enum.take(requests(setup), -2)
    assert original.id == request.id
    assert {original.status, original.last_error_code} == {"failed", "absent_instance_recovered"}
    assert Repo.reload!(attempt).network_error_code == "absent_instance_recovered"
    assert %CodexTurn{status: "interrupted", first_visible_output_at: nil} = Repo.get_by!(CodexTurn, request_id: request.id)
    assert successor.status == "succeeded"
    assert Repo.get_by!(RequestClientRetryLink, predecessor_request_id: original.id).successor_request_id == successor.id

    for id <- [original.id, successor.id] do
      assert Repo.all(from(l in LedgerEntry, where: l.request_id == ^id, order_by: l.entry_kind, select: l.entry_kind)) == ["release", "reservation", "settlement"]
    end

    assert FakeUpstream.count(upstream) == length(prefix) + 2
    # A later retry must still find the served successor through its link.
    assert response(retry.(), 200) =~ "response.completed"
    assert [^original, ^successor, last] = Enum.take(requests(setup), -3)
    assert Repo.get_by!(RequestClientRetryLink, predecessor_request_id: successor.id).successor_request_id == last.id
    assert :ok = FakeUpstream.verify!(upstream)
  end

  defp lose_admission_acknowledgement(setup, retry) do
    owner = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        Process.put({CodexPooler.Gateway.Runtime.Service, :runtime_authorization_barrier}, {owner, ref, {:reservation_commit, :after}})
        retry.()
      end)

    monitor = Process.monitor(task.pid)
    assert_receive {:runtime_authorization_barrier, ^ref, :reservation_commit, :after, executor}, 15_000
    [request] = requests(setup)

    logs =
      ExUnit.CaptureLog.capture_log(fn ->
        send(executor, {:runtime_authorization_failure, ref, DBConnection.ConnectionError.exception("synthetic acknowledgement loss")})
        assert Task.await(task, 15_000).status == 503
      end)

    assert logs =~ "runtime request refused before dispatch stage=reservation reason_class=DBConnection.ConnectionError"
    assert_receive {:DOWN, ^monitor, :process, ^executor, :normal}, 15_000
    CodexPooler.ExecutionProofSupport.publish_terminal!(%{owner_execution_id: request.admission_execution_id, owner_instance_id: request.admission_instance_id, owner_instance_boot_id: request.admission_instance_boot_id, owner_process_id: request.admission_process_id})
  end

  defp assert_recovery_guards(request, attempt, retry) do
    turn = from(t in CodexTurn, where: t.request_id == ^request.id)
    row = from(r in Request, where: r.id == ^request.id)
    {1, _} = Repo.update_all(turn, set: [first_visible_output_at: attempt.started_at])
    assert json_response(retry.(), 409)["error"]["code"] == "duplicate_turn"
    {1, _} = Repo.update_all(turn, set: [first_visible_output_at: nil])
    {1, _} = Repo.update_all(row, set: [native_client_retry_digest: :crypto.strong_rand_bytes(32)])
    assert json_response(retry.(), 409)["error"]["code"] == "duplicate_turn"
    {1, _} = Repo.update_all(row, set: [native_client_retry_digest: request.native_client_retry_digest])
    assert Repo.reload!(attempt).status == "in_progress"
  end

  defp record_slot(identity, slot, time) do
    {:ok, _} = InstancePresence.record_heartbeat(identity, time)
    {1, _} = Repo.update_all(from(i in InstancePresence.Instance, where: i.instance_id == ^identity.instance_id), set: [slot_id: slot])
  end

  defp requests(setup), do: Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id, order_by: r.admitted_at))

  defp suffix(:opening), do: []
  defp suffix(:steered_continuation), do: native_text_input("synthetic steer")
  defp suffix(:tool_continuation), do: [%{"type" => "function_call_output", "call_id" => "call_example", "output" => "ok"}]

  defp post_turn(conn, setup, thread, mode, arm) do
    metadata = CodexPooler.JSON.encode!(%{"thread_id" => thread, "turn_id" => "synthetic_turn", "request_kind" => "turn"})
    input = native_text_input("synthetic question") ++ suffix(arm)
    payload = %{"model" => setup.model.exposed_model_id, "input" => input, "stream" => true, "client_metadata" => %{"x-codex-turn-metadata" => metadata}}

    conn
    |> recycle()
    |> auth(setup)
    |> put_req_header("session-id", thread)
    |> put_req_header("x-codex-window-id", "#{thread}:0")
    |> then(&if mode == "lite", do: put_req_header(&1, "x-openai-internal-codex-responses-lite", "true"), else: &1)
    |> post("/backend-api/codex/responses", payload)
  end
end
