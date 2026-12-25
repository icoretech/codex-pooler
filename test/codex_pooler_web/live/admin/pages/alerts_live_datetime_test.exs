defmodule CodexPoolerWeb.Admin.AlertsLiveDatetimeTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Alerts
  alias CodexPooler.Alerts.Schemas.AlertDeliveryAttempt
  alias CodexPooler.Repo

  setup :register_and_log_in_user

  test "alert times follow the operator's time zone and format", %{conn: conn, user: user} do
    user |> Ecto.Changeset.change(datetime_format: "short", timezone: "Europe/Rome") |> Repo.update!()
    pool = pool_fixture()
    %{identity: identity} = upstream_assignment_fixture(pool)
    rule = alert_rule_fixture(pool, %{rule_kind: "upstream_saved_reset_banked_first_seen", scope_type: "upstream_identity"})

    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: "alerts:v2:upstream_saved_reset_banked_first_seen:upstream_identity:#{identity.id}",
               scope_type: "upstream_identity",
               rule_kind: rule.rule_kind,
               severity: "info",
               upstream_identity_id: identity.id,
               matched_at: ~U[2026-07-02 22:30:00.000000Z],
               safe_evidence_snapshot: %{"next_reset_expires_at" => "2026-07-03T22:15:00Z", "latest_reset_expires_at" => "2026-07-04T10:00:00Z"},
               targets: [%{rule_id: rule.id, pool_id: pool.id}]
             })

    attempt = sent_attempt!(incident, alert_channel_fixture(), ~U[2026-07-02 22:31:00.000000Z])
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents")

    assert has_element?(view, "#alert-incident-row-#{incident.id}-last-seen", "2026-07-03 00:30")
    assert has_element?(view, "#alert-incident-row-#{incident.id}-delivery-attempt-#{attempt.id}-meta", "2026-07-03 00:31")
    assert has_element?(view, "#alert-incident-row-#{incident.id}-detail", "next expires 2026-07-04 00:15; latest expires 2026-07-04 12:00")
    assert has_element?(view, "#admin-notifications-dropdown [title='2026-07-03 00:30']")
  end

  defp sent_attempt!(incident, channel, at) do
    %AlertDeliveryAttempt{}
    |> AlertDeliveryAttempt.changeset(%{
      incident_id: incident.id,
      channel_id: channel.id,
      attempt_number: 1,
      status: AlertDeliveryAttempt.sent_status(),
      scheduled_at: at,
      attempted_at: at,
      completed_at: at,
      created_at: at,
      updated_at: at
    })
    |> Repo.insert!()
  end
end
