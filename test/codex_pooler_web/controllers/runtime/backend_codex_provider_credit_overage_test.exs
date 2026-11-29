defmodule CodexPoolerWeb.Runtime.BackendCodexProviderCreditOverageTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import CodexPoolerWeb.Runtime.BackendCodexTestSupport, only: [auth: 2, gateway_setup: 2, native_text_input: 1, start_upstream: 1]

  alias CodexPooler.Accounting.{Attempt, Request}
  alias CodexPooler.{FakeUpstream, ProviderCreditsFixtures, Repo}
  alias CodexPooler.Upstreams.Quota.CapacityFactsStore
  alias CodexPooler.Upstreams.Reconciliation.PoolReconciliation

  @usage "/backend-api/wham/usage"
  @fallback "/backend-api/codex/usage"
  @responses "/backend-api/codex/responses"

  for {included, cap, basis} <- [
        {:weekly_credit_only, false, :provider_credits},
        {:weekly_credit_only, true, :denied},
        {:included, true, :included}
      ] do
    test "WHAM credit overage cap #{cap} with #{included} routes as #{basis}" do
      now = DateTime.utc_now()
      receipt = put_in(ProviderCreditsFixtures.usage_payload(unquote(included), now: now), ["credits", "overage_limit_reached"], unquote(cap))

      upstream =
        start_upstream(
          FakeUpstream.repeat_last([
            FakeUpstream.expect_request(method: "GET", path: @usage, respond: FakeUpstream.json_response(receipt)),
            FakeUpstream.expect_request(method: "GET", path: @fallback, respond: FakeUpstream.json_response(%{"detail" => "Not Found"}, 404)),
            FakeUpstream.expect_request(method: "POST", path: @responses, respond: completed_stream())
          ])
        )

      setup = gateway_setup(upstream, quota?: false)
      identity = Repo.update!(Ecto.Changeset.change(setup.identity, allow_provider_credits: true))
      assert {:ok, polled, probe} = PoolReconciliation.refresh_quota_and_probe_from_usage(identity, setup.assignment, observed_at: now)
      assert probe.usage_path == @usage
      assert {:ok, %{balance: "25"} = facts} = CapacityFactsStore.load(polled.metadata)
      assert get_in(polled.metadata, ["quota_credit_balance", "balance"]) == 25

      conn =
        build_conn()
        |> auth(setup)
        |> post(@responses, %{"model" => setup.model.exposed_model_id, "input" => native_text_input("synthetic credit fixture"), "stream" => true})

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      attempts = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      counts = FakeUpstream.physical_counts(upstream)
      assert %{usage: 2, consume: 0, websocket_generation: 0, other: 0} = counts
      assert :ok = FakeUpstream.verify!(upstream)

      assert_outcome(unquote(basis), conn, request, attempts, counts.http_generation, facts)
    end
  end

  defp assert_outcome(:denied, conn, request, attempts, sends, facts) do
    assert {conn.status, sends, attempts} == {429, 0, []}
    assert get_in(json_response(conn, 429), ["error", "code"]) == "quota_exhausted"
    assert %Request{status: "rejected", last_error_code: "quota_exhausted"} = request
    assert %{credit_permission: :unavailable, denial_category: :spend_limit} = facts
  end

  defp assert_outcome(basis, conn, request, attempts, sends, facts) do
    assert response(conn, 200) =~ "response.completed"
    assert sends == 1
    assert %Request{status: "succeeded"} = request
    assert [%Attempt{status: "succeeded", response_metadata: metadata}] = attempts

    case basis do
      :provider_credits ->
        assert get_in(metadata, ["provider_credits_admission", "capacity_basis"]) == "provider_credits"
        assert facts.credit_permission == :available

      :included ->
        assert get_in(metadata, ["provider_credits_admission", "capacity_basis"]) == "included_window"
        assert %{included_permission: :available, credit_permission: :unavailable} = facts
    end
  end

  defp completed_stream do
    event = %{"type" => "response.completed", "response" => %{"id" => "resp_synthetic_credit_overage", "status" => "completed", "output" => [], "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}}}
    FakeUpstream.sse_stream([{"response.completed", event}])
  end
end
