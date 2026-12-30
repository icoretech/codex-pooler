defmodule CodexPoolerWeb.Admin.UsageCapLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures
  import Ecto.Query
  import CodexPoolerWeb.Runtime.BackendCodexTestSupport, only: [start_upstream: 1]

  alias CodexPooler.{Accounts, FakeUpstream, ProviderCreditsFixtures, Repo}
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.Upstreams.Quota.Windows, as: QuotaWindows
  alias CodexPooler.Upstreams.Reconciliation.PoolReconciliation
  alias CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment

  @detection_timeout_ms 15_000

  setup :register_and_log_in_user

  test "list and cockpit reserve a share of each window and independently clear it", %{conn: conn} do
    fixture = shared_account!()
    identity = fixture.identity
    {:ok, list, _} = live(conn, ~p"/admin/upstreams?#{%{"pool_id" => fixture.b.id}}")
    {:ok, cockpit, _} = live(conn, ~p"/admin/upstreams/#{identity.id}")

    render_click(element(list, list_action(identity)))

    for id <- ["usage-cap-percent", "usage-cap-five-hour-percent"] do
      assert has_element?(list, "#usage-cap-policy-dialog ##{id}[type='range'][min='0'][max='99'][step='1'][value='0']")
      assert has_element?(list, "##{id}-control[phx-hook='QuotaReserve'] output[for='#{id}'].tabular-nums.font-medium:not(.font-mono)", "Off")
    end

    assert has_element?(list, "#usage-cap-policy-dialog-eyebrow", "Upstream account · Synthetic usage cap")
    assert has_element?(list, "#usage-cap-policy-help", "how much quota to keep")
    assert has_element?(list, "#usage-cap-policy-running-help", "A running turn can finish")
    assert has_element?(list, "#usage-cap-policy-redemption-help", "automatic saved resets")

    render_change(form(list, "#usage-cap-policy-form", %{"usage_cap_policy" => %{"reserve_percent" => "20", "five_hour_reserve_percent" => "35"}}))
    render_submit(form(list, "#usage-cap-policy-form"))
    assert %{usage_cap_percent: 80, five_hour_usage_cap_percent: 65} = Repo.reload!(identity)
    refute has_element?(list, "#usage-cap-policy-form")
    assert has_element?(list, "#flash-info", "Usage cap updated")

    await_element!(cockpit, "#upstream-quota-limit-weekly-usage-cap-marker[data-cap-percent='80'][style*='left: 20%']")
    assert has_element?(list, "#upstream-account-#{identity.id}-limit-weekly-usage-cap-marker[data-cap-percent='80'][style*='left: 20%'][aria-label='Stop at 20% remaining'][title='Stop at 20% remaining']")

    assert has_element?(list, "#upstream-account-#{identity.id}-limit-primary_5h-usage-cap-marker[data-reserve-percent='35'][style*='left: 35%']")
    await_element!(cockpit, "#upstream-quota-limit-primary_5h-usage-cap-marker[data-cap-percent='65'][style*='left: 35%']")
    assert has_element?(cockpit, "#upstream-quota-limit-primary_5h-observations-open[title='Stop at 35% remaining'][aria-describedby='upstream-quota-limit-primary_5h-usage-cap-marker']")
    assert has_element?(list, "#upstream-account-#{identity.id}-limit-weekly-observations-open[title='Stop at 20% remaining']")

    events = Repo.all(from audit in AuditEvent, where: audit.action == "upstream_account.usage_cap_policy_update", select: audit.pool_id)
    assert Enum.sort(events) == Enum.sort([fixture.a.id, fixture.b.id])

    render_click(element(cockpit, "#usage-cap-policy-open"))
    assert has_element?(cockpit, "#usage-cap-percent[value='20']")
    assert has_element?(cockpit, "#usage-cap-five-hour-percent[value='35']")
    render_submit(form(cockpit, "#usage-cap-policy-form", %{"usage_cap_policy" => %{"reserve_percent" => "0"}}))
    assert %{usage_cap_percent: nil, five_hour_usage_cap_percent: 65} = Repo.reload!(identity)
    assert has_element?(cockpit, "#upstream-quota-limit-primary_5h-usage-cap-marker")
    await_absent!(list, "#upstream-account-#{identity.id}-limit-weekly-usage-cap-marker")
    refute has_element?(cockpit, "#upstream-quota-limit-weekly-usage-cap-marker")
    render_click(element(cockpit, "#usage-cap-policy-open"))
    render_submit(form(cockpit, "#usage-cap-policy-form", %{"usage_cap_policy" => %{"five_hour_reserve_percent" => "0"}}))
    assert is_nil(Repo.reload!(identity).five_hour_usage_cap_percent)
    await_absent!(list, "#upstream-account-#{identity.id}-limit-primary_5h-usage-cap-marker")
  end

  test "an edit on another view invalidates the open form before a second operator can save", %{conn: conn} do
    %{identity: identity} = shared_account!()
    {:ok, list, _} = live(conn, ~p"/admin/upstreams")
    {:ok, cockpit, _} = live(conn, ~p"/admin/upstreams/#{identity.id}")
    render_click(element(list, list_action(identity)))
    render_click(element(cockpit, "#usage-cap-policy-open"))
    render_change(form(cockpit, "#usage-cap-policy-form", %{"usage_cap_policy" => %{"reserve_percent" => "15"}}))
    render_submit(form(list, "#usage-cap-policy-form", %{"usage_cap_policy" => %{"five_hour_reserve_percent" => "25"}}))
    await_absent!(cockpit, "#usage-cap-policy-form")
    assert has_element?(cockpit, "#flash-error", "The reserves changed")
    render_submit(cockpit, "save_usage_cap_policy", %{"usage_cap_policy" => %{"reserve_percent" => "15", "five_hour_reserve_percent" => "0"}})
    assert %{usage_cap_percent: nil, five_hour_usage_cap_percent: 75} = Repo.reload!(identity)
  end

  test "an existing long cap opens in remaining units and a five-hour cap alone can hold the account", %{conn: conn, scope: scope} do
    %{identity: identity} = shared_account!()
    assert {:ok, _} = CodexPooler.Upstreams.update_usage_cap_policy_for_scope(scope, identity, %{usage_cap_percent: 80})
    {:ok, list, _} = live(conn, ~p"/admin/upstreams")
    render_click(element(list, list_action(identity)))
    assert has_element?(list, "#usage-cap-percent[value='20']")
    assert has_element?(list, "#usage-cap-five-hour-percent[value='0']")
    assert has_element?(list, "#usage-cap-percent-control output", "20%")
    render_submit(form(list, "#usage-cap-policy-form", %{"usage_cap_policy" => %{"five_hour_reserve_percent" => "99"}}))
    assert %{usage_cap_percent: 80, five_hour_usage_cap_percent: 1} = Repo.reload!(identity)
    assert has_element?(list, "#upstream-account-#{identity.id} [data-role='upstream-routing-cell']", "Held by usage cap")
    assert has_element?(list, "#upstream-account-#{identity.id}-limit-primary_5h-usage-cap-marker[title='Stop at 99% remaining']")
  end

  test "a reached weekly cap appears in the routing footer and cockpit verdict", %{conn: conn, scope: scope} do
    fixture = shared_account!()
    assert {:ok, _} = CodexPooler.Upstreams.update_usage_cap_policy_for_scope(scope, fixture.identity.id, %{usage_cap_percent: 10})
    {:ok, list, _} = live(conn, ~p"/admin/upstreams")
    {:ok, cockpit, _} = live(conn, ~p"/admin/upstreams/#{fixture.identity.id}")
    assert has_element?(list, "#upstream-account-#{fixture.identity.id} [data-role='upstream-routing-cell']", "Held by usage cap")
    assert has_element?(cockpit, "#upstream-routing-verdict", "Held by usage cap")
    assert has_element?(cockpit, "#upstream-quota-limit-weekly-usage-cap-marker[style*='left: 90%']")
    refute has_element?(list, "#upstream-account-#{fixture.identity.id}-limit-weekly [data-role='usage-cap-reached']")
  end

  test "a plan without a weekly window carries the cap on its 30-day row", %{conn: conn} do
    pool = pool_fixture(%{name: "Synthetic monthly cap Pool"})
    %{identity: identity} = active_upstream_assignment_fixture(pool, %{account_label: "Synthetic monthly cap"})
    reset_at = DateTime.utc_now() |> DateTime.add(20, :day) |> DateTime.truncate(:second)

    assert {:ok, [_monthly]} =
             QuotaWindows.upsert_quota_windows(identity, [
               %{quota_key: "account", window_kind: "primary", window_minutes: 43_200, used_percent: Decimal.new("35"), reset_at: reset_at, source: "codex_usage_api", source_precision: "observed", quota_scope: "account", quota_family: "account", freshness_state: "fresh"}
             ])

    identity |> Ecto.Changeset.change(usage_cap_percent: 30, five_hour_usage_cap_percent: 80) |> Repo.update!()
    {:ok, list, _} = live(conn, ~p"/admin/upstreams?#{%{"pool_id" => pool.id}}")

    assert has_element?(list, "#upstream-account-#{identity.id}-limit-primary_30d-usage-cap-marker[data-cap-percent='30'][style*='left: 70%']")
    assert has_element?(list, "#upstream-account-#{identity.id} [data-role='upstream-routing-cell']", "Held by usage cap")
    refute has_element?(list, "#upstream-account-#{identity.id}-usage-cap-unmeasurable")
    assert has_element?(list, "#upstream-account-#{identity.id}-five-hour-usage-cap-unmeasurable", "20% reserve is inactive")
  end

  test "an account without a weekly or 30-day window says the cap has no effect", %{conn: conn} do
    pool = pool_fixture(%{name: "Synthetic windowless cap Pool"})
    %{identity: identity} = active_upstream_assignment_fixture(pool, %{account_label: "Synthetic windowless cap"})
    identity |> Ecto.Changeset.change(usage_cap_percent: 40) |> Repo.update!()
    {:ok, list, _} = live(conn, ~p"/admin/upstreams?#{%{"pool_id" => pool.id}}")

    assert has_element?(list, "#upstream-account-#{identity.id}-usage-cap-unmeasurable", "60% reserve is inactive")
    refute has_element?(list, "[data-role='usage-cap-marker']")
    {:ok, cockpit, _} = live(conn, ~p"/admin/upstreams/#{identity.id}")
    assert has_element?(cockpit, "#cockpit-usage-cap-unmeasurable", "weekly or 30-day quota reading")
  end

  test "out-of-range and non-numeric values show a form error and save nothing", %{conn: conn} do
    fixture = shared_account!()
    {:ok, list, _} = live(conn, ~p"/admin/upstreams")
    render_click(element(list, list_action(fixture.identity)))

    for field <- ["reserve_percent", "five_hour_reserve_percent"], bad <- ["", "100", "-5", "abc", "8.5", %{}] do
      values = Map.put(%{"reserve_percent" => "30", "five_hour_reserve_percent" => "25"}, field, bad)
      render_submit(list, "save_usage_cap_policy", %{"usage_cap_policy" => values})
      assert has_element?(list, "#usage-cap-policy-form [role='alert']")
    end

    assert is_nil(Repo.reload!(fixture.identity).five_hour_usage_cap_percent)

    assert is_nil(Repo.reload!(fixture.identity).usage_cap_percent)
    assert Repo.aggregate(from(audit in AuditEvent, where: audit.action == "upstream_account.usage_cap_policy_update"), :count) == 0
  end

  test "forged extra fields are rejected and never retarget another identity", %{conn: conn} do
    fixture = shared_account!()
    other = upstream_assignment_fixture(fixture.a).identity
    {:ok, list, _} = live(conn, ~p"/admin/upstreams")
    render_click(element(list, list_action(fixture.identity)))
    refute has_element?(list, "#usage-cap-policy-form input[name*='identity'], #usage-cap-policy-form input[name*='pool']")
    render_submit(list, "save_usage_cap_policy", %{"usage_cap_policy" => %{"reserve_percent" => "30", "five_hour_reserve_percent" => "10", "identity_id" => other.id}})
    assert has_element?(list, "#usage-cap-policy-form [role='alert']")
    assert is_nil(Repo.reload!(fixture.identity).usage_cap_percent)
    assert is_nil(Repo.reload!(other).usage_cap_percent)
  end

  test "one-Pool operators get no control and forged saves change nothing", %{scope: scope} do
    fixture = shared_account!()
    %{conn: conn} = restricted_operator!(scope, [fixture.a])
    {:ok, list, _} = live(conn, ~p"/admin/upstreams")
    {:ok, cockpit, _} = live(conn, ~p"/admin/upstreams/#{fixture.identity.id}")
    refute has_element?(list, list_action(fixture.identity))
    refute has_element?(cockpit, "#usage-cap-policy-open")

    render_click(list, "open_usage_cap_policy", %{"id" => fixture.identity.id})
    render_click(cockpit, "open_usage_cap_policy", %{"id" => fixture.identity.id})

    for view <- [list, cockpit] do
      refute has_element?(view, "#usage-cap-policy-form")
      render_submit(view, "save_usage_cap_policy", %{"usage_cap_policy" => %{"reserve_percent" => "50", "five_hour_reserve_percent" => "25"}})
      assert has_element?(view, "#flash-error")
    end

    assert is_nil(Repo.reload!(fixture.identity).usage_cap_percent)
    assert Repo.aggregate(from(audit in AuditEvent, where: audit.action == "upstream_account.usage_cap_policy_update"), :count) == 0
  end

  defp shared_account! do
    a = pool_fixture(%{name: "Synthetic usage cap Pool A"})
    b = pool_fixture(%{name: "Synthetic usage cap Pool B"})
    now = DateTime.utc_now()
    payload = ProviderCreditsFixtures.usage_payload(:included, now: now, window: :mixed)
    fake = start_upstream({:path_json, ProviderCreditsFixtures.usage_routes(payload)})
    %{identity: identity, assignment: assignment} = active_upstream_assignment_fixture(a, %{account_label: "Synthetic usage cap", metadata: %{"usage_base_url" => FakeUpstream.url(fake), "base_url" => FakeUpstream.url(fake)}})
    Repo.insert!(%PoolUpstreamAssignment{pool_id: b.id, upstream_identity_id: identity.id, assignment_label: "Synthetic shared assignment", status: "active", health_status: "active", eligibility_status: "eligible", created_at: now, updated_at: now, metadata: %{}})
    assert {:ok, identity} = PoolReconciliation.refresh_quota_from_usage(identity, assignment)
    %{a: a, b: b, identity: identity, assignment: assignment, fake: fake}
  end

  defp list_action(identity), do: "#usage-cap-policy-upstream-account-#{identity.id}"

  defp restricted_operator!(scope, pools) do
    %{user: operator} = operator_fixture(scope, %{"email" => unique_user_email(), "role" => "instance_admin", "password_change_required" => "false"})
    Enum.each(pools, &operator_pool_assignment_fixture(operator, &1, created_by_user_id: scope.user.id))
    assert {:ok, %{token: token}} = Accounts.login_user(%{"email" => operator.email, "password" => valid_user_password()})
    %{user: operator, conn: build_conn() |> log_in_user(operator, token)}
  end

  defp await_element!(view, selector), do: await_predicate!(fn -> has_element?(view, selector) end)
  defp await_absent!(view, selector), do: await_predicate!(fn -> not has_element?(view, selector) end)
  defp await_predicate!(predicate), do: await_predicate!(predicate, System.monotonic_time(:millisecond) + @detection_timeout_ms)

  defp await_predicate!(predicate, deadline) do
    if predicate.() do
      :ok
    else
      assert System.monotonic_time(:millisecond) < deadline, "mounted usage cap state was not observed"

      receive do
      after
        10 -> await_predicate!(predicate, deadline)
      end
    end
  end
end
