defmodule CodexPoolerWeb.Admin.AlertsLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Alerts
  alias CodexPooler.Alerts.Schemas.AlertChannel
  alias CodexPooler.Alerts.Schemas.AlertDeliveryAttempt
  alias CodexPooler.Alerts.Schemas.AlertIncident
  alias CodexPooler.Alerts.Schemas.AlertRule
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.InstanceSettings.AppSecretCrypto
  alias CodexPooler.Pools
  alias CodexPooler.Repo
  setup :register_and_log_in_user

  test "email channel language picker persists the selected language and displays it on the channel row", %{conn: conn} do
    {:ok, view, _html} = live(put_locale(conn, "zh-CN"), ~p"/admin/alerts?tab=channels")
    assert has_element?(view, "#alert-channel-locale option[value='en'][selected]")
    assert has_element?(view, "label", "邮件语言")

    view |> form("#alerts-channel-form", alert_channel: %{channel_type: "email", display_name: "Localized channel", email_to: "localized-alerts@example.com", locale: "zh-CN"}) |> render_submit()

    channel = Repo.get_by!(AlertChannel, display_name: "Localized channel")
    assert channel.locale == "zh-CN"
    assert has_element?(view, "#alert-channel-row-#{channel.id}-locale", "邮件语言：简体中文")

    view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    assert has_element?(view, "#alert-channel-locale option[value='zh-CN'][selected]")
  end

  test "webhook channel form hides email language and rejects a submitted language", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    view |> form("#alerts-channel-form", alert_channel: %{channel_type: "webhook"}) |> render_change()
    refute has_element?(view, "#alert-channel-locale")

    render_submit(view, "save_channel", %{"alert_channel" => %{"channel_type" => "webhook", "display_name" => "Rejected localized webhook", "endpoint_url" => "https://alerts.example.com/notify", "locale" => "zh-CN"}})

    refute Repo.get_by(AlertChannel, display_name: "Rejected localized webhook")
  end

  test "renders rule workspace and creates a Pool alert rule", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-create", name: "Alerts Create"})

    {:ok, view, _html} = live(conn, ~p"/admin/alerts")

    assert has_element?(view, "#admin-alerts-live")
    assert has_element?(view, "#alerts-tab-rules[aria-selected='true']", "Rules")
    assert has_element?(view, "#alerts-rules-section")
    assert has_element?(view, "#alerts-rule-form")
    refute has_element?(view, "#alerts-create-rule-action")
    assert has_element?(view, "#alert-rule-model")
    assert has_element?(view, "#alert-rule-model-scope-field", "Model scope")
    assert has_element?(view, "#alert-rule-model[placeholder='All models']")
    assert has_element?(view, "#alert-rule-route-class")
    assert has_element?(view, "#alert-rule-route-class option[value='']", "All route classes")
    assert has_element?(view, "#alert-rule-route-class-help", "worst-wins")

    assert has_element?(
             view,
             "#alert-rule-model-scope-help",
             "Leave blank to evaluate all models"
           )

    assert has_element?(view, "#alert-rule-pool-id option[value='#{pool.id}']", pool.name)

    view
    |> element("#alerts-rule-form")
    |> render_submit(%{
      "alert_rule" => %{
        "pool_id" => pool.id,
        "rule_kind" => "pool_low_usable_assignments",
        "display_name" => "Low assignment coverage",
        "severity" => "warning",
        "state" => AlertRule.active_state(),
        "cooldown_minutes" => "45",
        "model" => "gpt-6.1-sol",
        "route_class" => "proxy_stream",
        "min_usable_assignments" => "3"
      }
    })

    assert {:ok, [rule]} = Alerts.list_rules(scope, pool_id: pool.id)
    assert rule.display_name == "Low assignment coverage"
    assert rule.rule_kind == "pool_low_usable_assignments"
    assert rule.min_usable_assignments == 3
    assert rule.model == "gpt-6.1-sol"
    assert Map.get(rule, :route_class) == "proxy_stream"

    assert has_element?(view, "#alert-rule-row-#{rule.id}", "Low assignment coverage")
    assert has_element?(view, "#alert-rule-row-#{rule.id}-pool", pool.name)
    assert has_element?(view, "#alert-rule-row-#{rule.id}-state", "Enabled")
    assert has_element?(view, "#alert-rule-row-#{rule.id}-threshold", "Minimum 3")
    assert has_element?(view, "#alert-rule-row-#{rule.id}-route-class", "proxy_stream")
    assert has_element?(view, "#alert-rule-edit-#{rule.id}")
    assert has_element?(view, "#alert-rule-disable-#{rule.id}")
    assert has_element?(view, "#alert-rule-delete-#{rule.id}")
  end

  @tag :saved_reset_banked_first_seen
  test "creates saved reset first-seen rule with info default and no irrelevant fields", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} =
      Pools.create_pool(scope, %{
        slug: "alerts-saved-reset-default",
        name: "Alerts Saved Reset Default"
      })

    {:ok, view, _html} = live(conn, ~p"/admin/alerts")

    assert has_element?(
             view,
             "#alert-rule-kind option[value='upstream_saved_reset_banked_first_seen']",
             "First-seen banked saved reset"
           )

    view
    |> element("#alerts-rule-form")
    |> render_change(%{
      "alert_rule" => %{
        "pool_id" => pool.id,
        "rule_kind" => "upstream_saved_reset_banked_first_seen",
        "display_name" => "Saved reset first seen",
        "state" => AlertRule.active_state(),
        "cooldown_minutes" => "30"
      }
    })

    assert has_element?(view, "#alert-rule-no-extra-fields", "banked saved reset")
    refute has_element?(view, "#alert-rule-route-class-field")
    refute has_element?(view, "#alert-rule-target-state")
    refute has_element?(view, "#alert-rule-window-selector")
    refute has_element?(view, "#alert-rule-threshold-used-percent")
    refute has_element?(view, "#alert-rule-min-usable-assignments")

    view
    |> element("#alerts-rule-form")
    |> render_submit(%{
      "alert_rule" => %{
        "pool_id" => pool.id,
        "rule_kind" => "upstream_saved_reset_banked_first_seen",
        "display_name" => "Saved reset first seen",
        "state" => AlertRule.active_state(),
        "cooldown_minutes" => "30"
      }
    })

    assert {:ok, [rule]} = Alerts.list_rules(scope, pool_id: pool.id)
    assert rule.rule_kind == "upstream_saved_reset_banked_first_seen"
    assert rule.scope_type == "upstream_identity"
    assert rule.severity == "info"
    assert is_nil(rule.target_state)
    assert is_nil(rule.window_selector)
    assert is_nil(rule.threshold_used_percent)
    assert is_nil(rule.min_usable_assignments)

    assert has_element?(view, "#alert-rule-row-#{rule.id}", "Saved reset first seen")
    assert has_element?(view, "#alert-rule-row-#{rule.id}-kind", "First-seen banked saved reset")

    assert has_element?(
             view,
             "#alert-rule-row-#{rule.id}-threshold",
             "First banked reset observed"
           )
  end

  @tag :saved_reset_banked_first_seen
  test "saved reset rule severity preserves explicit create and edit values", %{
    conn: conn,
    scope: scope
  } do
    {:ok, explicit_pool} =
      Pools.create_pool(scope, %{
        slug: "alerts-saved-reset-explicit",
        name: "Alerts Saved Reset Explicit"
      })

    {:ok, edit_pool} =
      Pools.create_pool(scope, %{
        slug: "alerts-saved-reset-edit",
        name: "Alerts Saved Reset Edit"
      })

    existing_rule =
      alert_rule_fixture(edit_pool,
        created_by_user_id: scope.user.id,
        rule_kind: "upstream_saved_reset_banked_first_seen",
        scope_type: "upstream_identity",
        severity: "warning",
        display_name: "Saved reset edit severity",
        cooldown_minutes: 30
      )

    {:ok, view, _html} = live(conn, ~p"/admin/alerts")

    view
    |> element("#alerts-rule-form")
    |> render_submit(%{
      "alert_rule" => %{
        "pool_id" => explicit_pool.id,
        "rule_kind" => "upstream_saved_reset_banked_first_seen",
        "display_name" => "Saved reset explicit severity",
        "severity" => "warning",
        "state" => AlertRule.active_state(),
        "cooldown_minutes" => "30"
      }
    })

    assert {:ok, [explicit_rule]} = Alerts.list_rules(scope, pool_id: explicit_pool.id)
    assert explicit_rule.severity == "warning"

    view
    |> element("#alert-rule-edit-#{existing_rule.id}")
    |> render_click()

    view
    |> element("#alerts-rule-form")
    |> render_submit(%{
      "alert_rule" => %{
        "pool_id" => edit_pool.id,
        "rule_kind" => "upstream_saved_reset_banked_first_seen",
        "display_name" => "Saved reset edit severity updated",
        "state" => AlertRule.active_state(),
        "cooldown_minutes" => "45"
      }
    })

    edited_rule = Repo.get!(AlertRule, existing_rule.id)
    assert edited_rule.severity == "warning"
    assert edited_rule.cooldown_minutes == 45
  end

  # An account waiting for reauthorization is critical whatever the rule says, so
  # the editor must not offer another severity for that condition.
  for {target_state, shown} <- [{"reauth_required", "critical"}, {"refresh_failed", "info"}] do
    test "the severity shown for a #{target_state} rule is the one its incidents get", %{conn: conn, scope: scope} do
      {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-auth-severity", name: "Alerts Auth Severity"})
      upstream_assignment_fixture(pool, %{identity_status: unquote(target_state)})
      {:ok, view, _html} = live(conn, ~p"/admin/alerts")

      view |> form("#alerts-rule-form", alert_rule: %{pool_id: pool.id, severity: "info"}) |> render_change()
      view |> form("#alerts-rule-form", alert_rule: %{rule_kind: "upstream_auth_state"}) |> render_change()
      view |> form("#alerts-rule-form", alert_rule: %{target_state: unquote(target_state), display_name: "Auth"}) |> render_change()
      view |> form("#alerts-rule-form") |> render_submit()

      rule = Repo.one!(AlertRule)
      view |> element("#alert-rule-edit-#{rule.id}") |> render_click()

      assert [%{action: :match, match_attrs: %{severity: unquote(shown)}}] = Alerts.evaluate_rule(rule)
      assert has_element?(view, "#alert-rule-severity option[selected][value='#{unquote(shown)}']")
      assert has_element?(view, "#alert-rule-severity[disabled]") == (unquote(target_state) == "reauth_required")
    end
  end

  test "edits an existing alert rule from the rules table", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-edit", name: "Alerts Edit"})

    rule =
      alert_rule_fixture(pool,
        created_by_user_id: scope.user.id,
        display_name: "Original alert rule",
        cooldown_minutes: 30,
        model: "gpt-4.1",
        route_class: "proxy_stream"
      )

    {:ok, view, _html} = live(conn, ~p"/admin/alerts")

    view
    |> element("#alert-rule-edit-#{rule.id}")
    |> render_click()

    assert has_element?(view, "#alerts-rule-form-panel", "Edit rule")
    assert has_element?(view, "#alert-rule-model[value='gpt-4.1']")
    assert has_element?(view, "#alert-rule-route-class option[selected][value='proxy_stream']")

    view
    |> element("#alerts-rule-form")
    |> render_submit(%{
      "alert_rule" => %{
        "pool_id" => pool.id,
        "rule_kind" => "pool_no_usable_assignments",
        "display_name" => "Updated alert rule",
        "severity" => "critical",
        "state" => AlertRule.active_state(),
        "cooldown_minutes" => "60",
        "model" => "gpt-6.1-sol",
        "route_class" => "proxy_compact"
      }
    })

    updated_rule = Repo.get!(AlertRule, rule.id)
    assert updated_rule.display_name == "Updated alert rule"
    assert updated_rule.cooldown_minutes == 60
    assert updated_rule.model == "gpt-6.1-sol"
    assert Map.get(updated_rule, :route_class) == "proxy_compact"
    assert has_element?(view, "#alert-rule-row-#{rule.id}", "Updated alert rule")
    assert has_element?(view, "#alert-rule-row-#{rule.id}-route-class", "proxy_compact")
    assert has_element?(view, "#alerts-rule-form-panel", "Create rule")
  end

  describe "clearing optional fields of an existing rule" do
    test "a blank model scope and route class widen the rule", %{conn: conn, scope: scope} do
      {view, rule} = open_rule_editor(conn, scope, model: "gpt-4.1", route_class: "proxy_stream")

      html = view |> form("#alerts-rule-form", alert_rule: %{model: "", route_class: ""}) |> render_submit()

      assert html =~ "Alert rule updated"
      assert %AlertRule{model: nil, route_class: nil} = Repo.get!(AlertRule, rule.id)
    end

    test "a model left on a kind without model scope stays cleared once its field is gone", %{conn: conn, scope: scope} do
      {view, rule} = open_rule_editor(conn, scope, rule_kind: "upstream_auth_state", scope_type: "upstream_identity", target_state: "reauth_required", model: "gpt-4.1")

      view |> form("#alerts-rule-form", alert_rule: %{model: ""}) |> render_change()
      refute has_element?(view, "#alert-rule-model")
      view |> form("#alerts-rule-form", alert_rule: %{display_name: "Cleared"}) |> render_change()
      refute has_element?(view, "#alert-rule-model")
      view |> form("#alerts-rule-form") |> render_submit()

      assert %AlertRule{model: nil, display_name: "Cleared"} = Repo.get!(AlertRule, rule.id)
    end

    test "control: a rename keeps the model scope and route class", %{conn: conn, scope: scope} do
      {view, rule} = open_rule_editor(conn, scope, model: "gpt-4.1", route_class: "proxy_stream")

      view |> form("#alerts-rule-form", alert_rule: %{display_name: "Renamed"}) |> render_submit()

      assert %AlertRule{model: "gpt-4.1", route_class: "proxy_stream", display_name: "Renamed"} = Repo.get!(AlertRule, rule.id)
    end

    for {kind, scope_type, field, stored} <- [{"upstream_quota_threshold", "upstream_identity", :threshold_used_percent, 60}, {"pool_low_usable_assignments", "pool", :min_usable_assignments, 5}] do
      test "a blank #{field} is stored as unset", %{conn: conn, scope: scope} do
        {view, rule} = open_rule_editor(conn, scope, [{:rule_kind, unquote(kind)}, {:scope_type, unquote(scope_type)}, {unquote(field), unquote(stored)}])

        view |> form("#alerts-rule-form", alert_rule: %{unquote(field) => ""}) |> render_submit()

        assert Map.fetch!(Repo.get!(AlertRule, rule.id), unquote(field)) == nil
      end

      test "a rule created with a blank #{field} keeps it unset across a rename", %{conn: conn, scope: scope} do
        {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-blank-optional", name: "Alerts Blank Optional"})
        {:ok, view, _html} = live(conn, ~p"/admin/alerts")
        view |> form("#alerts-rule-form", alert_rule: %{pool_id: pool.id, rule_kind: unquote(kind)}) |> render_change()
        view |> form("#alerts-rule-form", alert_rule: %{unquote(field) => "", display_name: "Blank"}) |> render_submit()
        rule = Repo.one!(AlertRule)
        assert Map.fetch!(rule, unquote(field)) == nil

        view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
        view |> form("#alerts-rule-form", alert_rule: %{display_name: "Renamed"}) |> render_submit()

        renamed = Repo.get!(AlertRule, rule.id)
        assert renamed.display_name == "Renamed"
        assert Map.fetch!(renamed, unquote(field)) == nil
      end
    end
  end

  test "a rule and a channel made on this page deliver an incident", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-linked", name: "Alerts Linked"})
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    view |> form("#alerts-channel-form", alert_channel: %{display_name: "Operations", email_to: "ops@example.com"}) |> render_submit()
    assert {:ok, [%{id: channel_id}]} = Alerts.list_channels(scope)

    view |> element("#alerts-tab-rules") |> render_click()
    view |> form("#alerts-rule-form", alert_rule: %{pool_id: pool.id, display_name: "Delivered", channel_ids: [channel_id]}) |> render_change()
    view |> form("#alerts-rule-form") |> render_submit()
    rule = Repo.one!(AlertRule)

    incident = alert_incident_fixture(pool: pool)
    alert_incident_target_fixture(incident, rule, pool)
    assert [%{channel_id: ^channel_id}] = Alerts.list_incident_delivery_channels_due(incident)

    # The editor opens with the stored choice, so a rename keeps it.
    view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    assert has_element?(view, "#alert-rule-channel-#{channel_id}[checked]")
    view |> form("#alerts-rule-form", alert_rule: %{display_name: "Renamed"}) |> render_submit()
    assert [%{channel_id: ^channel_id}] = Alerts.list_incident_delivery_channels_due(incident)

    view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    view |> form("#alerts-rule-form", alert_rule: %{channel_ids: [""]}) |> render_submit()
    assert Repo.get!(AlertRule, rule.id).display_name == "Renamed"
    assert Alerts.list_incident_delivery_channels_due(incident) == []
  end

  test "a channel deleted elsewhere leaves the rule editor usable", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-channel-gone", name: "Alerts Channel Gone"})
    channel = alert_channel_fixture(created_by_user_id: scope.user.id)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts")
    view |> form("#alerts-rule-form", alert_rule: %{pool_id: pool.id, display_name: "Linked", channel_ids: [channel.id]}) |> render_change()
    assert {:ok, _deleted} = Alerts.delete_channel(scope, channel.id)

    view |> form("#alerts-rule-form") |> render_submit()
    assert has_element?(view, "#flash-error", "Delivery channel was not found")
    refute has_element?(view, "#alert-rule-channel-#{channel.id}")

    view |> form("#alerts-rule-form") |> render_submit()
    assert %AlertRule{display_name: "Linked"} = Repo.one!(AlertRule)
  end

  test "disables an active alert rule", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-disable", name: "Alerts Disable"})

    rule =
      alert_rule_fixture(pool,
        created_by_user_id: scope.user.id,
        display_name: "Disable alert rule",
        state: AlertRule.active_state()
      )

    {:ok, view, _html} = live(conn, ~p"/admin/alerts")

    view
    |> element("#alert-rule-disable-#{rule.id}")
    |> render_click()

    disabled_rule = Repo.get!(AlertRule, rule.id)
    assert disabled_rule.state == AlertRule.disabled_state()
    assert disabled_rule.disabled_at
    assert has_element?(view, "#alert-rule-row-#{rule.id}-state", "Disabled")
    refute has_element?(view, "#alert-rule-disable-#{rule.id}")
  end

  @tag :stale_alert_editor
  test "saving an open rule editor preserves a row disable and unsaved edits", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "stale-rule", name: "Stale rule"})
    rule = alert_rule_fixture(pool, created_by_user_id: scope.user.id, state: AlertRule.active_state())
    {:ok, view, _html} = live(conn, ~p"/admin/alerts")

    view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    view |> form("#alerts-rule-form", alert_rule: %{display_name: "Unsaved rule rename"}) |> render_change()
    view |> element("#alert-rule-disable-#{rule.id}") |> render_click()
    disabled = Repo.get!(AlertRule, rule.id)
    assert disabled.state == AlertRule.disabled_state()
    assert has_element?(view, "#alert-rule-state option[selected][value='disabled']")

    view |> form("#alerts-rule-form") |> render_submit()

    saved = Repo.get!(AlertRule, rule.id)
    assert saved.state == AlertRule.disabled_state()
    assert saved.disabled_at == disabled.disabled_at
    assert saved.display_name == "Unsaved rule rename"
    assert has_element?(view, "#alert-rule-row-#{rule.id}-state", "Disabled")

    view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    view |> form("#alerts-rule-form", alert_rule: %{state: AlertRule.active_state()}) |> render_submit()
    enabled = Repo.get!(AlertRule, rule.id)
    assert enabled.state == AlertRule.active_state()
    assert is_nil(enabled.disabled_at)
  end

  @tag :stale_alert_editor
  test "saving an open channel editor preserves a row disable and unsaved edits", %{conn: conn, scope: scope} do
    {:ok, channel} = Alerts.create_channel(scope, %{channel_type: "email", display_name: "Stale channel", state: AlertChannel.active_state(), email_to: "alerts@example.com"})
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")

    view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    view |> form("#alerts-channel-form", alert_channel: %{display_name: "Unsaved channel rename"}) |> render_change()
    view |> element("#alert-channel-disable-#{channel.id}") |> render_click()
    disabled = Repo.get!(AlertChannel, channel.id)
    assert disabled.state == AlertChannel.disabled_state()
    assert has_element?(view, "#alert-channel-state option[selected][value='disabled']")

    view |> form("#alerts-channel-form") |> render_submit()

    saved = Repo.get!(AlertChannel, channel.id)
    assert saved.state == AlertChannel.disabled_state()
    assert saved.disabled_at == disabled.disabled_at
    assert saved.display_name == "Unsaved channel rename"
    assert has_element?(view, "#alert-channel-row-#{channel.id}-state", "Disabled")

    view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    view |> form("#alerts-channel-form", alert_channel: %{state: AlertChannel.active_state()}) |> render_submit()
    enabled = Repo.get!(AlertChannel, channel.id)
    assert enabled.state == AlertChannel.active_state()
    assert is_nil(enabled.disabled_at)
  end

  @tag :stale_alert_editor_cross_tab
  test "a stale rule editor cannot overwrite another tab's disable or rename", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "stale-rule-tabs", name: "Stale rule tabs"})
    rule = alert_rule_fixture(pool, created_by_user_id: scope.user.id, display_name: "Original rule")
    {:ok, stale_view, _html} = live(conn, ~p"/admin/alerts")
    {:ok, current_view, _html} = live(conn, ~p"/admin/alerts")
    stale_view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    current_view |> element("#alert-rule-disable-#{rule.id}") |> render_click()
    current_view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    current_view |> form("#alerts-rule-form", alert_rule: %{display_name: "Current rule name"}) |> render_submit()
    current = Repo.get!(AlertRule, rule.id)

    stale_view |> form("#alerts-rule-form", alert_rule: %{display_name: "Stale rule name"}) |> render_submit()

    assert Repo.get!(AlertRule, rule.id) == current
    assert has_element?(stale_view, "#alerts-rule-form-panel", "changed since you opened")
    assert has_element?(stale_view, "#alert-rule-display-name[value='Stale rule name']")
    stale_view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    assert has_element?(stale_view, "#alert-rule-display-name[value='Current rule name']")
    assert has_element?(stale_view, "#alert-rule-state option[selected][value='disabled']")
  end

  @tag :stale_alert_editor_disable
  test "disabling from a stale rule editor cannot refresh away another tab's revision", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "stale-rule-disable", name: "Stale rule disable"})
    rule = alert_rule_fixture(pool, created_by_user_id: scope.user.id, display_name: "Original rule")
    {:ok, stale_view, _html} = live(conn, ~p"/admin/alerts")
    {:ok, current_view, _html} = live(conn, ~p"/admin/alerts")
    stale_view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    stale_view |> form("#alerts-rule-form", alert_rule: %{display_name: "Unsaved stale rule edit"}) |> render_change()
    current_view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    current_view |> form("#alerts-rule-form", alert_rule: %{display_name: "Current rule name", cooldown_minutes: "60"}) |> render_submit()
    current = Repo.get!(AlertRule, rule.id)
    events = audit_events_for_target(rule.id)

    disable_html = stale_view |> element("#alert-rule-disable-#{rule.id}") |> render_click()
    stale_view |> form("#alerts-rule-form") |> render_submit()

    assert Repo.get!(AlertRule, rule.id).display_name == "Current rule name"
    assert Repo.get!(AlertRule, rule.id) == current
    assert audit_events_for_target(rule.id) == events
    assert disable_html =~ "Alert rule changed. Reopen it before disabling"
    assert has_element?(stale_view, "#alert-rule-display-name[value='Unsaved stale rule edit']")
    assert has_element?(stale_view, "#alerts-rule-form-panel", "changed since you opened")

    stale_view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    stale_view |> element("#alert-rule-disable-#{rule.id}") |> render_click()
    assert Repo.get!(AlertRule, rule.id).state == AlertRule.disabled_state()
    assert Repo.get!(AlertRule, rule.id).display_name == "Current rule name"
  end

  @tag :stale_alert_editor_disable
  test "disabling from a stale channel editor cannot refresh away another tab's revision", %{conn: conn, scope: scope} do
    {:ok, channel} = Alerts.create_channel(scope, %{channel_type: "email", display_name: "Original channel", state: AlertChannel.active_state(), email_to: "alerts@example.com"})
    {:ok, stale_view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    {:ok, current_view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    stale_view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    stale_view |> form("#alerts-channel-form", alert_channel: %{display_name: "Unsaved stale channel edit"}) |> render_change()
    current_view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    current_view |> form("#alerts-channel-form", alert_channel: %{display_name: "Current channel name", email_to: "current@example.com"}) |> render_submit()
    current = Repo.get!(AlertChannel, channel.id)
    events = audit_events_for_target(channel.id)

    disable_html = stale_view |> element("#alert-channel-disable-#{channel.id}") |> render_click()
    stale_view |> form("#alerts-channel-form") |> render_submit()

    assert Repo.get!(AlertChannel, channel.id).display_name == "Current channel name"
    assert Repo.get!(AlertChannel, channel.id) == current
    assert audit_events_for_target(channel.id) == events
    assert disable_html =~ "Alert channel changed. Reopen it before disabling"
    assert has_element?(stale_view, "#alert-channel-display-name[value='Unsaved stale channel edit']")
    assert has_element?(stale_view, "#alerts-channel-form-panel", "changed since you opened")

    stale_view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    stale_view |> element("#alert-channel-disable-#{channel.id}") |> render_click()
    assert Repo.get!(AlertChannel, channel.id).state == AlertChannel.disabled_state()
    assert Repo.get!(AlertChannel, channel.id).display_name == "Current channel name"
  end

  test "disabling another rule preserves the open rule editor", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "independent-rule-editor", name: "Independent rule editor"})
    editing = alert_rule_fixture(pool, created_by_user_id: scope.user.id)
    other = alert_rule_fixture(pool, created_by_user_id: scope.user.id)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts")
    view |> element("#alert-rule-edit-#{editing.id}") |> render_click()
    view |> form("#alerts-rule-form", alert_rule: %{display_name: "Retained rule edit"}) |> render_change()
    view |> element("#alert-rule-disable-#{other.id}") |> render_click()
    assert has_element?(view, "#alert-rule-state option[selected][value='active']")
    view |> form("#alerts-rule-form") |> render_submit()
    assert Repo.get!(AlertRule, editing.id).display_name == "Retained rule edit"
    assert Repo.get!(AlertRule, editing.id).state == AlertRule.active_state()
    assert Repo.get!(AlertRule, other.id).state == AlertRule.disabled_state()
  end

  test "disabling another channel preserves the open channel editor", %{conn: conn, scope: scope} do
    editing = alert_channel_fixture(created_by_user_id: scope.user.id)
    other = alert_channel_fixture(created_by_user_id: scope.user.id)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    view |> element("#alert-channel-edit-#{editing.id}") |> render_click()
    view |> form("#alerts-channel-form", alert_channel: %{display_name: "Retained channel edit"}) |> render_change()
    view |> element("#alert-channel-disable-#{other.id}") |> render_click()
    assert has_element?(view, "#alert-channel-state option[selected][value='active']")
    view |> form("#alerts-channel-form") |> render_submit()
    assert Repo.get!(AlertChannel, editing.id).display_name == "Retained channel edit"
    assert Repo.get!(AlertChannel, editing.id).state == AlertChannel.active_state()
    assert Repo.get!(AlertChannel, other.id).state == AlertChannel.disabled_state()
  end

  @tag :stale_alert_editor_cross_tab
  test "a stale channel editor cannot overwrite another tab's disable or rename", %{conn: conn, scope: scope} do
    {:ok, channel} = Alerts.create_channel(scope, %{channel_type: "email", display_name: "Original channel", state: AlertChannel.active_state(), email_to: "alerts@example.com"})
    {:ok, stale_view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    {:ok, current_view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    stale_view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    current_view |> element("#alert-channel-disable-#{channel.id}") |> render_click()
    current_view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    current_view |> form("#alerts-channel-form", alert_channel: %{display_name: "Current channel name"}) |> render_submit()
    current = Repo.get!(AlertChannel, channel.id)

    stale_view |> form("#alerts-channel-form", alert_channel: %{display_name: "Stale channel name"}) |> render_submit()

    assert Repo.get!(AlertChannel, channel.id) == current
    assert has_element?(stale_view, "#alerts-channel-form-panel", "changed since you opened")
    assert has_element?(stale_view, "#alert-channel-display-name[value='Stale channel name']")
    stale_view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    assert has_element?(stale_view, "#alert-channel-display-name[value='Current channel name']")
    assert has_element?(stale_view, "#alert-channel-state option[selected][value='disabled']")
  end

  test "deletes an alert rule through the confirmation form", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-delete", name: "Alerts Delete"})

    rule =
      alert_rule_fixture(pool,
        created_by_user_id: scope.user.id,
        display_name: "Delete alert rule"
      )

    {:ok, view, _html} = live(conn, ~p"/admin/alerts")

    view
    |> element("#alert-rule-delete-#{rule.id}")
    |> render_click()

    assert has_element?(view, "#alert-rule-delete-dialog[open]", "Delete ")
    assert has_element?(view, "#alert-rule-delete-form")

    view
    |> element("#alert-rule-delete-form")
    |> render_submit(%{"alert_rule_delete" => %{"id" => rule.id}})

    refute Repo.get(AlertRule, rule.id)
    refute has_element?(view, "#alert-rule-row-#{rule.id}")
    refute has_element?(view, "#alert-rule-delete-dialog")
  end

  test "deleting another rule leaves the open rule editor untouched", %{conn: conn, scope: scope} do
    {view, edited} = open_rule_editor(conn, scope, display_name: "Edited rule", model: "example-model", route_class: "proxy_stream")
    other = alert_rule_fixture(Repo.get!(Pools.Pool, edited.pool_id), created_by_user_id: scope.user.id, display_name: "Other rule")
    render_patch(view, ~p"/admin/alerts?tab=rules")
    view |> form("#alerts-rule-form", alert_rule: %{display_name: "Typed name"}) |> render_change()

    delete_rule_through_dialog(view, other)

    refute Repo.get(AlertRule, other.id)
    assert has_element?(view, "#alerts-rule-form-panel", "Edit rule")
    assert has_element?(view, "#alert-rule-display-name[value='Typed name']")
    view |> form("#alerts-rule-form") |> render_submit()
    assert %AlertRule{display_name: "Typed name", model: "example-model", route_class: "proxy_stream"} = Repo.get!(AlertRule, edited.id)
  end

  test "deleting the edited rule returns the editor to a new rule", %{conn: conn, scope: scope} do
    {view, edited} = open_rule_editor(conn, scope, display_name: "Edited rule")

    delete_rule_through_dialog(view, edited)

    refute has_element?(view, "#alerts-rule-form-panel", "Edit rule")
    view |> form("#alerts-rule-form", alert_rule: %{display_name: "Next rule"}) |> render_submit()
    assert [%AlertRule{display_name: "Next rule"}] = Repo.all(from rule in AlertRule, where: rule.pool_id == ^edited.pool_id)
  end

  @tag :stale_alert_editor_cross_tab
  test "a stale rule delete dialog keeps the updated rule and asks for review", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "stale-rule-delete", name: "Stale rule delete"})
    rule = alert_rule_fixture(pool, created_by_user_id: scope.user.id, display_name: "Original rule")
    {:ok, stale_view, _html} = live(conn, ~p"/admin/alerts")
    {:ok, current_view, _html} = live(conn, ~p"/admin/alerts")

    stale_view |> element("#alert-rule-delete-#{rule.id}") |> render_click()
    current_view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    current_view |> form("#alerts-rule-form", alert_rule: %{display_name: "Current rule"}) |> render_submit()

    stale_view |> element("#alert-rule-delete-form") |> render_submit(%{"alert_rule_delete" => %{"id" => rule.id}})

    assert Repo.get!(AlertRule, rule.id).display_name == "Current rule"
    assert has_element?(stale_view, "#alert-rule-row-#{rule.id}", "Current rule")
    assert has_element?(stale_view, "#flash-error", "changed before it could be deleted")
  end

  test "assigned admin cannot create a rule for a hidden Pool and hidden Pool data is not rendered",
       %{
         scope: scope
       } do
    {:ok, assigned_pool} =
      Pools.create_pool(scope, %{slug: "alerts-assigned", name: "Alerts Assigned"})

    {:ok, hidden_pool} =
      Pools.create_pool(scope, %{slug: "alerts-hidden", name: "Alerts Hidden Secret"})

    %{user: admin, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => "alerts-assigned-admin@example.com",
        "role" => "instance_admin",
        "password_change_required" => "false"
      })

    operator_pool_assignment_fixture(admin, assigned_pool, created_by_user_id: scope.user.id)

    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => admin.email, "password" => temporary_password})

    admin_conn = log_in_user(build_conn(), admin, token)
    {:ok, view, html} = live(admin_conn, ~p"/admin/alerts")

    assert has_element?(
             view,
             "#alert-rule-pool-id option[value='#{assigned_pool.id}']",
             assigned_pool.name
           )

    refute html =~ hidden_pool.id
    refute html =~ hidden_pool.name
    refute html =~ hidden_pool.slug

    response =
      view
      |> element("#alerts-rule-form")
      |> render_submit(%{
        "alert_rule" => %{
          "pool_id" => hidden_pool.id,
          "rule_kind" => "pool_no_usable_assignments",
          "display_name" => "Hidden Pool rule",
          "severity" => "critical",
          "state" => AlertRule.active_state(),
          "cooldown_minutes" => "30"
        }
      })

    assert response =~ "Pool is not available for this operator"
    refute response =~ hidden_pool.id
    refute response =~ hidden_pool.name
    refute response =~ hidden_pool.slug

    assert {:ok, []} = Alerts.list_rules(scope, pool_id: hidden_pool.id)
    assert {:ok, []} = Alerts.list_rules(scope, pool_id: assigned_pool.id)
  end

  test "channels workspace creates an email channel", %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")

    assert has_element?(view, "#alerts-tab-channels[aria-selected='true']", "Channels")
    assert has_element?(view, "#alerts-channels-section")
    assert has_element?(view, "#alerts-channel-form")
    refute has_element?(view, "#alerts-create-channel-action")
    assert has_element?(view, "#alert-channel-email-to")

    view
    |> element("#alerts-channel-form")
    |> render_submit(%{
      "alert_channel" => %{
        "channel_type" => "email",
        "display_name" => "Operations email",
        "state" => AlertChannel.active_state(),
        "email_to" => "ops-alerts@example.com"
      }
    })

    assert {:ok, [channel]} = Alerts.list_channels(scope)
    assert channel.channel_type == "email"
    assert channel.email_to == "ops-alerts@example.com"

    assert has_element?(view, "#alert-channel-row-#{channel.id}", "Operations email")
    assert has_element?(view, "#alert-channel-row-#{channel.id}-type", "Email")

    assert has_element?(
             view,
             "#alert-channel-row-#{channel.id}-endpoint",
             "ops-alerts@example.com"
           )

    # Only webhooks are signed, so an email channel lacks nothing.
    refute has_element?(view, "#alert-channel-row-#{channel.id}-secret", "not configured")
    assert has_element?(view, "#alert-channel-row-#{channel.id}-secret", "Not applicable")

    assert has_element?(view, "#alert-channel-disable-#{channel.id}")
  end

  test "an email channel without email delivery says that it cannot deliver", %{conn: conn, scope: scope} do
    CodexPooler.TestAppEnv.restore_on_exit(CodexPooler.Mailer, [])
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    refute has_element?(view, "#alert-channel-email-unavailable")

    Application.put_env(:codex_pooler, CodexPooler.Mailer, adapter: nil)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    assert has_element?(view, "#alert-channel-email-unavailable", "Email delivery is unavailable until SMTP is configured.")

    view |> form("#alerts-channel-form", alert_channel: %{display_name: "Undelivered", email_to: "ops-alerts@example.com"}) |> render_submit()
    assert {:ok, [_channel]} = Alerts.list_channels(scope)

    view |> form("#alerts-channel-form", alert_channel: %{channel_type: "webhook"}) |> render_change()
    refute has_element?(view, "#alert-channel-email-unavailable")
  end

  test "creates a webhook channel with masked endpoint and write-only signing secret", %{
    conn: conn,
    scope: scope
  } do
    full_endpoint =
      "https://hooks.example.com/alerts/team-token/critical?token=query-secret&auth=bearer"

    signing_secret = "whsec_live_hidden_value"

    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")

    view
    |> element("#alerts-channel-form")
    |> render_change(%{"alert_channel" => %{"channel_type" => "webhook"}})

    assert has_element?(view, "#alert-channel-webhook-url")
    assert has_element?(view, "#alert-channel-webhook-signing-secret")
    assert has_element?(view, "#alert-channel-webhook-signing-secret-clear")

    response =
      view
      |> element("#alerts-channel-form")
      |> render_submit(%{
        "alert_channel" => %{
          "channel_type" => "webhook",
          "display_name" => "Incident webhook",
          "state" => AlertChannel.active_state(),
          "endpoint_url" => full_endpoint,
          "webhook_signing_secret" => signing_secret,
          "webhook_signing_secret_action" => "preserve"
        }
      })

    assert {:ok, [channel]} = Alerts.list_channels(scope)
    assert channel.channel_type == "webhook"
    assert channel.endpoint_host == "hooks.example.com"
    assert channel.endpoint_path_prefix =~ "/aler..."
    assert channel.webhook_signing_secret_key_version == "v1"

    assert has_element?(view, "#alert-channel-row-#{channel.id}", "Incident webhook")
    assert has_element?(view, "#alert-channel-row-#{channel.id}-endpoint", "hooks.example.com")
    assert has_element?(view, "#alert-channel-row-#{channel.id}-secret", "configured")

    html_after_save = render(view)
    refute response =~ full_endpoint
    refute response =~ "team-token"
    refute response =~ "query-secret"
    refute response =~ signing_secret
    refute html_after_save =~ full_endpoint
    refute html_after_save =~ "team-token"
    refute html_after_save =~ "query-secret"
    refute html_after_save =~ signing_secret

    view
    |> element("#alert-channel-edit-#{channel.id}")
    |> render_click()

    edit_html = render(view)
    refute edit_html =~ full_endpoint
    refute edit_html =~ "team-token"
    refute edit_html =~ "query-secret"
    refute edit_html =~ signing_secret

    {:ok, _remounted_view, remounted_html} = live(conn, ~p"/admin/alerts?tab=channels")
    refute remounted_html =~ full_endpoint
    refute remounted_html =~ "team-token"
    refute remounted_html =~ "query-secret"
    refute remounted_html =~ signing_secret
  end

  test "a webhook signing secret is stored with its exact bytes and a blank one keeps it", %{conn: conn} do
    signing_secret = " outer-space-secret "
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    view |> element("#alerts-channel-form") |> render_change(%{"alert_channel" => %{"channel_type" => "webhook"}})

    view
    |> form("#alerts-channel-form", alert_channel: %{display_name: "Exact secret", endpoint_url: "https://hooks.example.com/alerts/exact", webhook_signing_secret: signing_secret})
    |> render_submit()

    channel = Repo.one!(AlertChannel)
    assert stored_signing_secret(channel) == signing_secret

    view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    view |> form("#alerts-channel-form", alert_channel: %{display_name: "Renamed", webhook_signing_secret: "   "}) |> render_submit()

    renamed = Repo.get!(AlertChannel, channel.id)
    assert renamed.display_name == "Renamed"
    assert stored_signing_secret(renamed) == signing_secret
  end

  test "edits and disables an alert channel", %{conn: conn, scope: scope} do
    assert {:ok, channel} =
             Alerts.create_channel(scope, %{
               channel_type: "email",
               display_name: "Original channel",
               state: AlertChannel.active_state(),
               email_to: "original@example.com"
             })

    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")

    view
    |> element("#alert-channel-edit-#{channel.id}")
    |> render_click()

    assert has_element?(view, "#alerts-channel-form-panel", "Edit channel")

    view
    |> element("#alerts-channel-form")
    |> render_submit(%{
      "alert_channel" => %{
        "channel_type" => "email",
        "display_name" => "Updated channel",
        "state" => AlertChannel.active_state(),
        "email_to" => "updated@example.com"
      }
    })

    assert {:ok, [updated]} = Alerts.list_channels(scope)
    assert updated.display_name == "Updated channel"
    assert updated.email_to == "updated@example.com"
    assert has_element?(view, "#alert-channel-row-#{channel.id}", "Updated channel")

    view
    |> element("#alert-channel-disable-#{channel.id}")
    |> render_click()

    assert {:ok, [disabled]} = Alerts.list_channels(scope)
    assert disabled.state == AlertChannel.disabled_state()
    assert disabled.disabled_at
    assert has_element?(view, "#alert-channel-row-#{channel.id}-state", "Disabled")
    refute has_element?(view, "#alert-channel-disable-#{channel.id}")
  end

  test "deletes an alert channel through the confirmation form", %{conn: conn, scope: scope} do
    assert {:ok, channel} =
             Alerts.create_channel(scope, %{
               channel_type: "email",
               display_name: "Delete channel",
               state: AlertChannel.active_state(),
               email_to: "delete-channel@example.com"
             })

    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")

    view
    |> element("#alert-channel-delete-#{channel.id}")
    |> render_click()

    assert has_element?(view, "#alert-channel-delete-dialog[open]", "Delete ")
    assert has_element?(view, "#alert-channel-delete-form")

    view
    |> element("#alert-channel-delete-form")
    |> render_submit(%{"alert_channel_delete" => %{"id" => channel.id}})

    assert {:ok, []} = Alerts.list_channels(scope)
    refute has_element?(view, "#alert-channel-row-#{channel.id}")
    refute has_element?(view, "#alert-channel-delete-dialog")
  end

  test "deleting another channel leaves the open channel editor untouched and deleting the edited one closes it", %{conn: conn, scope: scope} do
    [edited, other] =
      for name <- ["Edited channel", "Other channel"] do
        {:ok, channel} = Alerts.create_channel(scope, %{channel_type: "email", display_name: name, state: AlertChannel.active_state(), email_to: "alerts@example.com"})
        channel
      end

    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    view |> element("#alert-channel-edit-#{edited.id}") |> render_click()
    view |> form("#alerts-channel-form", alert_channel: %{display_name: "Typed name"}) |> render_change()

    delete_channel_through_dialog(view, other)

    assert has_element?(view, "#alerts-channel-form-panel", "Edit channel")
    assert has_element?(view, "#alert-channel-display-name[value='Typed name']")
    assert has_element?(view, "#alert-channel-email-to[value='alerts@example.com']")

    delete_channel_through_dialog(view, edited)

    refute has_element?(view, "#alerts-channel-form-panel", "Edit channel")
    view |> form("#alerts-channel-form", alert_channel: %{display_name: "Next channel", email_to: "next@example.com"}) |> render_submit()
    assert {:ok, [%{display_name: "Next channel"}]} = Alerts.list_channels(scope)
  end

  @tag :stale_alert_editor_cross_tab
  test "a stale channel delete dialog keeps the updated channel and asks for review", %{conn: conn, scope: scope} do
    {:ok, channel} = Alerts.create_channel(scope, %{channel_type: "email", display_name: "Original channel", state: AlertChannel.active_state(), email_to: "alerts@example.com"})
    {:ok, stale_view, _html} = live(conn, ~p"/admin/alerts?tab=channels")
    {:ok, current_view, _html} = live(conn, ~p"/admin/alerts?tab=channels")

    stale_view |> element("#alert-channel-delete-#{channel.id}") |> render_click()
    current_view |> element("#alert-channel-edit-#{channel.id}") |> render_click()
    current_view |> form("#alerts-channel-form", alert_channel: %{display_name: "Current channel"}) |> render_submit()

    stale_view |> element("#alert-channel-delete-form") |> render_submit(%{"alert_channel_delete" => %{"id" => channel.id}})

    assert Repo.get!(AlertChannel, channel.id).display_name == "Current channel"
    assert has_element?(stale_view, "#alert-channel-row-#{channel.id}", "Current channel")
    assert has_element?(stale_view, "#flash-error", "changed before it could be deleted")
  end

  test "incidents workspace renders filtered owner incident metadata without raw evidence", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} =
      Pools.create_pool(scope, %{slug: "alerts-incidents-owner", name: "Alerts Incidents Owner"})

    assert {:ok, channel} =
             Alerts.create_channel(scope, %{
               channel_type: "email",
               display_name: "Owner incident email",
               state: AlertChannel.active_state(),
               email_to: "owner-incidents@example.com"
             })

    assert {:ok, rule} =
             Alerts.create_rule(
               scope,
               alert_rule_attrs(pool, %{
                 display_name: "Owner incident rule",
                 severity: "critical",
                 channel_ids: [channel.id]
               })
             )

    raw_dedupe_key = "alert:owner-raw-dedupe-#{unique_suffix()}"
    raw_prompt = "raw prompt should not render #{unique_suffix()}"
    raw_header = "Bearer raw-header-#{unique_suffix()}"

    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: raw_dedupe_key,
               scope_type: "pool",
               rule_kind: rule.rule_kind,
               severity: rule.severity,
               pool_id: pool.id,
               matched_at: timestamp(~U[2026-05-31 09:00:00Z]),
               safe_evidence_snapshot: %{"prompt" => raw_prompt},
               suppression_metadata: %{"authorization" => raw_header},
               targets: [
                 %{
                   rule_id: rule.id,
                   pool_id: pool.id,
                   metadata: %{"authorization" => raw_header}
                 }
               ]
             })

    delivery_attempt_fixture(incident, channel, status: AlertDeliveryAttempt.sent_status())

    {:ok, view, html} = live(conn, ~p"/admin/alerts?tab=incidents")

    assert has_element?(view, "#alerts-tab-incidents[aria-selected='true']", "Incidents")
    assert has_element?(view, "#alerts-incidents-section")
    assert has_element?(view, "#alerts-incidents-filter-form")

    assert has_element?(
             view,
             "#alerts-incidents-filter-form[phx-hook='AdminFilterDropdowns'][phx-change='filter_incidents'][phx-submit='filter_incidents'].bg-transparent.p-0"
           )

    assert has_element?(
             view,
             "#alerts-incidents-filter-form [data-role='filter-fields'][data-layout='single-row']"
           )

    refute has_element?(view, "#alerts-incidents-filter-form-advanced")
    refute has_element?(view, "#alerts-incidents-filter-form", "Advanced filters")

    refute has_element?(view, "#alerts-incidents-filters")
    refute has_element?(view, "#alerts-incidents-section", "Incident filters")
    refute has_element?(view, "#alerts-incidents-filter-submit")
    refute has_element?(view, "#alerts-incidents-filter-clear")
    assert has_element?(view, "#filters_pool_id[type='hidden'][name='filters[pool_id]']")
    assert has_element?(view, "#filters_severity[type='hidden'][name='filters[severity]']")
    assert has_element?(view, "#filters_state[type='hidden'][name='filters[state]']")
    assert has_element?(view, "#filters_rule_id[type='hidden'][name='filters[rule_id]']")
    assert has_element?(view, "#filters_channel_id[type='hidden'][name='filters[channel_id]']")
    assert has_element?(view, "#alerts-incident-pool-filter [data-role='pool-filter-trigger']")
    assert has_element?(view, "#alerts-incident-severity-filter [aria-label='Severity']")
    assert has_element?(view, "#alerts-incident-state-filter [aria-label='State']")
    assert has_element?(view, "#alerts-incident-rule-filter [aria-label='Rule']")
    assert has_element?(view, "#alerts-incident-channel-filter [aria-label='Channel']")

    assert has_element?(
             view,
             "#alerts-incident-severity-filter [data-role='severity-filter-trigger'] [data-role='severity-filter-icon']"
           )

    assert has_element?(
             view,
             "#alerts-incident-state-filter [data-role='state-filter-trigger'] [data-role='state-filter-icon']"
           )

    assert has_element?(view, "#alert-incident-#{incident.id}")
    refute has_element?(view, "#alert-incident-card-#{incident.id}")

    assert has_element?(
             view,
             "#alert-incident-row-#{incident.id}-reason",
             "No usable assignments"
           )

    assert has_element?(view, "#alert-incident-row-#{incident.id}-severity", "Critical")
    assert has_element?(view, "#alert-incident-row-#{incident.id}-state", "Open")
    assert has_element?(view, "#alert-incident-row-#{incident.id}-delivery", "1 attempt")

    assert has_element?(
             view,
             "#alert-incident-row-#{incident.id}-impacted-pool-#{pool.id} [data-role='incident-impacted-pool-name']",
             pool.name
           )

    refute has_element?(view, "#alert-incident-row-#{incident.id}-hidden-pool-count")
    refute has_element?(view, "[data-role='incident-impacted-pool-slug']")
    refute html =~ raw_dedupe_key
    refute html =~ raw_prompt
    refute html =~ raw_header

    view
    |> element("#alerts-incident-severity-filter [data-role='severity-filter-option'][data-filter-value='warning']")
    |> render_click()

    assert_patch(view, ~p"/admin/alerts?#{%{"tab" => "incidents", "severity" => "warning"}}")
    assert has_element?(view, "#filters_severity[type='hidden'][value='warning']")

    {:ok, filtered_view, _filtered_html} =
      live(conn, ~p"/admin/alerts?tab=incidents&severity=warning")

    assert has_element?(filtered_view, "#alerts-incidents-empty-state")
    refute has_element?(filtered_view, "#alert-incident-#{incident.id}")
  end

  test "acknowledges and resolves incidents through scoped UI actions and audit events", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} =
      Pools.create_pool(scope, %{slug: "alerts-incident-actions", name: "Alerts Incident Actions"})

    assert {:ok, rule} =
             Alerts.create_rule(
               scope,
               alert_rule_attrs(pool, %{display_name: "Action incident rule"})
             )

    raw_dedupe_key = "alert:action-raw-dedupe-#{unique_suffix()}"
    raw_prompt = "raw action prompt #{unique_suffix()}"

    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: raw_dedupe_key,
               scope_type: "pool",
               rule_kind: rule.rule_kind,
               severity: rule.severity,
               pool_id: pool.id,
               matched_at: timestamp(~U[2026-05-31 11:00:00Z]),
               safe_evidence_snapshot: %{"prompt" => raw_prompt},
               suppression_metadata: %{},
               targets: [%{rule_id: rule.id, pool_id: pool.id, metadata: %{}}]
             })

    {:ok, view, html} = live(conn, ~p"/admin/alerts?tab=incidents")

    assert has_element?(view, "#alert-incident-acknowledge-#{incident.id}", "Acknowledge")
    assert has_element?(view, "#alert-incident-resolve-#{incident.id}", "Resolve")
    refute html =~ raw_dedupe_key
    refute html =~ raw_prompt

    view
    |> element("#alert-incident-acknowledge-#{incident.id}")
    |> render_click()

    acknowledged = Repo.get!(AlertIncident, incident.id)
    assert acknowledged.state == AlertIncident.acknowledged_state()
    assert acknowledged.acknowledged_at
    assert has_element?(view, "#alert-incident-row-#{incident.id}-state", "Acknowledged")
    refute has_element?(view, "#alert-incident-acknowledge-#{incident.id}")
    assert has_element?(view, "#alert-incident-resolve-#{incident.id}", "Resolve")

    assert audit_event("alert_incident.acknowledge", incident.id).actor_user_id == scope.user.id

    view
    |> element("#alert-incident-resolve-#{incident.id}")
    |> render_click()

    resolved = Repo.get!(AlertIncident, incident.id)
    assert resolved.state == AlertIncident.resolved_state()
    assert resolved.resolved_at
    assert has_element?(view, "#alert-incident-row-#{incident.id}-state", "Resolved")

    assert has_element?(
             view,
             "#alert-incident-#{incident.id}-actions-resolved",
             "No pending actions"
           )

    refute has_element?(view, "#alert-incident-resolve-#{incident.id}")

    resolve_audit = audit_event("alert_incident.resolve", incident.id)
    assert resolve_audit.actor_user_id == scope.user.id
    assert resolve_audit.details["previous_state"] == "acknowledged"
    assert resolve_audit.details["state"] == "resolved"

    audit_payload = inspect(audit_events_for_target(incident.id))
    refute audit_payload =~ raw_dedupe_key
    refute audit_payload =~ raw_prompt
  end

  test "incident delivery attempts render safe details on one ledger table", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} =
      Pools.create_pool(scope, %{slug: "alerts-delivery-details", name: "Alerts Delivery Details"})

    assert {:ok, channel} =
             Alerts.create_channel(scope, %{
               channel_type: "webhook",
               display_name: "Delivery detail webhook",
               state: AlertChannel.active_state(),
               endpoint_url: "https://hooks.example.com/alerts/team-secret?token=query-secret",
               webhook_signing_secret: "whsec_hidden_delivery_detail",
               webhook_signing_secret_action: "preserve"
             })

    assert {:ok, rule} =
             Alerts.create_rule(
               scope,
               alert_rule_attrs(pool, %{
                 display_name: "Delivery detail rule",
                 channel_ids: [channel.id]
               })
             )

    raw_dedupe_key = "alert:delivery-raw-dedupe-#{unique_suffix()}"
    raw_url = "https://hooks.example.com/alerts/team-secret?token=query-secret"
    raw_response_body = "raw response body #{unique_suffix()}"
    raw_email_body = "raw email body #{unique_suffix()}"
    raw_bearer = "Bearer delivery-token-#{unique_suffix()}"
    raw_cookie = "session=delivery-cookie-#{unique_suffix()}"
    raw_prompt = "raw delivery prompt #{unique_suffix()}"
    raw_idempotency_key = "idempotency-key-#{unique_suffix()}"

    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: raw_dedupe_key,
               scope_type: "pool",
               rule_kind: rule.rule_kind,
               severity: rule.severity,
               pool_id: pool.id,
               matched_at: timestamp(~U[2026-05-31 12:00:00Z]),
               safe_evidence_snapshot: %{"prompt" => raw_prompt},
               suppression_metadata: %{},
               targets: [%{rule_id: rule.id, pool_id: pool.id, metadata: %{}}]
             })

    sent_attempt =
      delivery_attempt_fixture(incident, channel,
        status: AlertDeliveryAttempt.sent_status(),
        attempted_at: timestamp(~U[2026-05-31 12:01:00Z]),
        completed_at: timestamp(~U[2026-05-31 12:01:01Z]),
        response_status_code: 202,
        response_metadata: %{
          "delivery_adapter" => "webhook",
          "channel_type" => "webhook",
          "endpoint_host" => "hooks.example.com",
          "endpoint_path_prefix" => "/aler...",
          "endpoint_fingerprint" => "abc123",
          "payload_bytes" => 321,
          "response_status_code" => 202,
          "delivery_status" => "sent",
          "response_body" => raw_response_body,
          "request_body" => raw_email_body,
          "endpoint_url" => raw_url,
          "authorization" => raw_bearer,
          "headers" => %{"cookie" => raw_cookie},
          "prompt" => raw_prompt,
          "idempotency_key" => raw_idempotency_key,
          "dedupe_key" => raw_dedupe_key
        }
      )

    failed_attempt =
      delivery_attempt_fixture(incident, channel,
        status: AlertDeliveryAttempt.failed_status(),
        attempt_number: 2,
        attempted_at: timestamp(~U[2026-05-31 12:02:00Z]),
        completed_at: timestamp(~U[2026-05-31 12:02:01Z]),
        retryable: false,
        failure_code: "webhook_http_401",
        failure_message: "authorization=#{raw_bearer}",
        failure_metadata: %{
          "failure_code" => "webhook_http_401",
          "failure_message" => "token=#{raw_bearer}",
          "retryable" => false,
          "response_body" => raw_response_body,
          "cookie" => raw_cookie
        }
      )

    {:ok, view, html} = live(conn, ~p"/admin/alerts?tab=incidents")

    assert has_element?(view, "#alert-incident-row-#{incident.id}-delivery-label", "2 attempts")

    assert has_element?(
             view,
             "#alert-incident-row-#{incident.id}-delivery-label",
             "needs attention"
           )

    assert has_element?(
             view,
             "#alert-incident-row-#{incident.id}-delivery-label",
             "latest failed"
           )

    for prefix <- ["alert-incident-row"] do
      assert has_element?(
               view,
               "##{prefix}-#{incident.id}-delivery-attempt-#{failed_attempt.id}",
               "Delivery detail webhook"
             )

      assert has_element?(
               view,
               "##{prefix}-#{incident.id}-delivery-attempt-#{failed_attempt.id}",
               "failed"
             )

      assert has_element?(
               view,
               "##{prefix}-#{incident.id}-delivery-attempt-#{failed_attempt.id}-details",
               "webhook_http_401"
             )

      assert has_element?(
               view,
               "##{prefix}-#{incident.id}-delivery-attempt-#{sent_attempt.id}-details",
               "hooks.example.com"
             )

      assert has_element?(
               view,
               "##{prefix}-#{incident.id}-delivery-attempt-#{sent_attempt.id}-details",
               "Payload bytes"
             )
    end

    refute html =~ raw_dedupe_key
    refute html =~ raw_response_body
    refute html =~ raw_email_body
    refute html =~ raw_url
    refute html =~ "team-secret"
    refute html =~ "query-secret"
    refute html =~ raw_bearer
    refute html =~ raw_cookie
    refute html =~ raw_prompt
    refute html =~ raw_idempotency_key
  end

  test "assigned admin incident tab redacts hidden impacted Pools and hidden channels", %{
    scope: scope
  } do
    {:ok, assigned_pool} =
      Pools.create_pool(scope, %{
        slug: "alerts-incident-assigned",
        name: "Alerts Incident Assigned"
      })

    {:ok, hidden_pool} =
      Pools.create_pool(scope, %{
        slug: "alerts-incident-hidden",
        name: "Alerts Incident Hidden Secret"
      })

    %{user: admin, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => "alerts-incident-admin@example.com",
        "role" => "instance_admin",
        "password_change_required" => "false"
      })

    operator_pool_assignment_fixture(admin, assigned_pool, created_by_user_id: scope.user.id)
    admin_scope = Scope.for_user(admin)

    assert {:ok, visible_channel} =
             Alerts.create_channel(admin_scope, %{
               channel_type: "email",
               display_name: "Visible incident email",
               state: AlertChannel.active_state(),
               email_to: "visible-incidents@example.com"
             })

    assert {:ok, hidden_channel} =
             Alerts.create_channel(scope, %{
               channel_type: "email",
               display_name: "Hidden incident email",
               state: AlertChannel.active_state(),
               email_to: "hidden-incidents@example.com"
             })

    assert {:ok, visible_rule} =
             Alerts.create_rule(
               admin_scope,
               alert_rule_attrs(assigned_pool, %{
                 rule_kind: "upstream_quota_threshold",
                 display_name: "Visible quota incident",
                 severity: "warning",
                 window_selector: "account_primary",
                 threshold_used_percent: Decimal.new("90"),
                 channel_ids: [visible_channel.id]
               })
             )

    assert {:ok, hidden_rule} =
             Alerts.create_rule(
               scope,
               alert_rule_attrs(hidden_pool, %{
                 rule_kind: "upstream_quota_threshold",
                 display_name: "Hidden quota incident",
                 severity: "warning",
                 window_selector: "account_primary",
                 threshold_used_percent: Decimal.new("90"),
                 channel_ids: [hidden_channel.id]
               })
             )

    %{identity: identity} = upstream_assignment_fixture(assigned_pool)
    raw_dedupe_key = "alert:assigned-hidden-dedupe-#{unique_suffix()}"
    raw_token = "hidden-token-#{unique_suffix()}"

    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: raw_dedupe_key,
               scope_type: "upstream_identity",
               rule_kind: "upstream_quota_threshold",
               severity: "warning",
               upstream_identity_id: identity.id,
               matched_at: timestamp(~U[2026-05-31 10:00:00Z]),
               safe_evidence_snapshot: %{"token" => raw_token},
               suppression_metadata: %{"cookie" => raw_token},
               targets: [
                 %{rule_id: visible_rule.id, pool_id: assigned_pool.id, metadata: %{}},
                 %{
                   rule_id: hidden_rule.id,
                   pool_id: hidden_pool.id,
                   metadata: %{"token" => raw_token}
                 }
               ]
             })

    delivery_attempt_fixture(incident, visible_channel, status: AlertDeliveryAttempt.sent_status())

    delivery_attempt_fixture(incident, hidden_channel, status: AlertDeliveryAttempt.failed_status())

    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => admin.email, "password" => temporary_password})

    admin_conn = log_in_user(build_conn(), admin, token)
    {:ok, view, html} = live(admin_conn, ~p"/admin/alerts?tab=incidents")

    assert has_element?(view, "#alert-incident-#{incident.id}")

    assert has_element?(
             view,
             "#alert-incident-row-#{incident.id}-impacted-pool-#{assigned_pool.id}",
             assigned_pool.name
           )

    assert has_element?(
             view,
             "#alert-incident-row-#{incident.id}-hidden-pool-count",
             "1 hidden impacted Pool"
           )

    assert has_element?(view, "#alert-incident-row-#{incident.id}-severity", "Warning")
    assert has_element?(view, "#alert-incident-row-#{incident.id}-state", "Open")
    assert has_element?(view, "#alert-incident-row-#{incident.id}-delivery", "1 attempt")
    refute has_element?(view, "#alert-incident-row-#{incident.id}-delivery", "needs attention")

    refute html =~ hidden_pool.id
    refute html =~ hidden_pool.name
    refute html =~ hidden_pool.slug
    refute html =~ hidden_rule.display_name
    refute html =~ hidden_channel.display_name
    refute html =~ hidden_channel.email_to
    refute html =~ raw_dedupe_key
    refute html =~ raw_token

    {:ok, blocked_view, blocked_html} =
      live(admin_conn, ~p"/admin/alerts?tab=incidents&pool_id=#{hidden_pool.id}")

    assert has_element?(blocked_view, "#alerts-incidents-filter-error-pool_id")
    assert has_element?(blocked_view, "#alerts-incidents-empty-state")
    refute blocked_html =~ hidden_pool.id
    refute blocked_html =~ hidden_pool.name
    refute blocked_html =~ hidden_pool.slug
  end

  defp open_rule_editor(conn, scope, attrs) do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "alerts-clear-optional", name: "Alerts Clear Optional"})
    rule = alert_rule_fixture(pool, [created_by_user_id: scope.user.id] ++ attrs)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts")
    view |> element("#alert-rule-edit-#{rule.id}") |> render_click()
    {view, rule}
  end

  defp delete_rule_through_dialog(view, rule) do
    view |> element("#alert-rule-delete-#{rule.id}") |> render_click()
    view |> element("#alert-rule-delete-form") |> render_submit(%{"alert_rule_delete" => %{"id" => rule.id}})
  end

  defp delete_channel_through_dialog(view, channel) do
    view |> element("#alert-channel-delete-#{channel.id}") |> render_click()
    view |> element("#alert-channel-delete-form") |> render_submit(%{"alert_channel_delete" => %{"id" => channel.id}})
  end

  defp stored_signing_secret(channel) do
    assert {:ok, secret} = AppSecretCrypto.decrypt(channel.webhook_signing_secret_ciphertext, channel.webhook_signing_secret_nonce, channel.webhook_signing_secret_aad)
    secret
  end

  defp alert_rule_attrs(pool, overrides) do
    overrides = Map.new(overrides)

    %{
      pool_id: pool.id,
      scope_type: "pool",
      rule_kind: Map.get(overrides, :rule_kind, "pool_no_usable_assignments"),
      display_name: Map.get(overrides, :display_name, "Pool usable assignment coverage"),
      severity: Map.get(overrides, :severity, "critical"),
      cooldown_minutes: Map.get(overrides, :cooldown_minutes, 30),
      state: Map.get(overrides, :state, AlertRule.active_state()),
      metadata: %{}
    }
    |> Map.merge(overrides)
  end

  defp delivery_attempt_fixture(incident, channel, attrs) do
    attrs = Map.new(attrs)
    now = now()

    %AlertDeliveryAttempt{}
    |> AlertDeliveryAttempt.changeset(%{
      incident_id: incident.id,
      channel_id: channel.id,
      attempt_number: Map.get(attrs, :attempt_number, 1),
      max_attempts: AlertDeliveryAttempt.fixed_max_attempts(),
      status: Map.fetch!(attrs, :status),
      scheduled_at: Map.get(attrs, :scheduled_at, now),
      attempted_at: Map.get(attrs, :attempted_at, now),
      completed_at: Map.get(attrs, :completed_at, now),
      response_status_code: Map.get(attrs, :response_status_code),
      retryable: Map.get(attrs, :retryable, false),
      failure_code: Map.get(attrs, :failure_code),
      failure_message: Map.get(attrs, :failure_message),
      response_metadata: Map.get(attrs, :response_metadata, %{}),
      failure_metadata: Map.get(attrs, :failure_metadata, %{}),
      created_at: now,
      updated_at: now
    })
    |> Repo.insert!()
  end

  defp audit_event(action, target_id) do
    Repo.one!(
      from event in AuditEvent,
        where: event.action == ^action and event.target_id == ^target_id,
        order_by: [desc: event.occurred_at, desc: event.id],
        limit: 1
    )
  end

  defp audit_events_for_target(target_id) do
    Repo.all(
      from event in AuditEvent,
        where: event.target_id == ^target_id,
        order_by: [asc: event.occurred_at, asc: event.id]
    )
  end

  defp timestamp(value), do: %{value | microsecond: {0, 6}}
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
  defp unique_suffix, do: System.unique_integer([:positive])
end
