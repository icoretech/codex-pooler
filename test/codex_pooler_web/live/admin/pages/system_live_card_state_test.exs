defmodule CodexPoolerWeb.Admin.SystemLiveCardStateTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias CodexPooler.InstanceSettings

  setup :register_and_log_in_user

  @cards [{"smtp", "smtp"}, {"metrics", "metrics"}, {"gateway", "gateway"}, {"gateway", "operator"}, {"gateway", "catalog"}, {"firewall", "ingress"}]

  describe "unsaved changes" do
    setup do
      {:ok, _settings} =
        InstanceSettings.update_system_settings(
          InstanceSettings.ensure_singleton!(),
          %{
            "gateway" => %{"model_context_window_overrides" => %{"gpt-example" => 200_000}},
            "ingress" => %{"firewall_allowlist" => ["203.0.113.10", "198.51.100.0/24"]},
            "smtp" => %{"enabled" => true, "host" => "smtp.example.com", "port" => 2525, "from" => "ops@example.com", "tls" => "never"}
          }
        )

      :ok
    end

    for {tab, group} <- @cards do
      test "the #{group} card is not changed by posting the values it shows", %{conn: conn} do
        {:ok, view, _html} = live(conn, ~p"/admin/system?#{%{tab: unquote(tab)}}")

        view |> form("#instance-settings-#{unquote(group)}-form") |> render_change(unused_field(unquote(group)))

        refute has_element?(view, "#instance-settings-#{unquote(group)}-status", "Unsaved changes")
      end
    end

    test "a number, a switch and an override that are put back leave nothing to save", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/system?tab=gateway")

      ttl = InstanceSettings.get!().files.upload_ttl_seconds

      for {changed, original} <- [
            {%{files: %{upload_ttl_seconds: "777"}}, %{files: %{upload_ttl_seconds: to_string(ttl)}}},
            {%{gateway: %{upstream_token_refresh_proactive_enabled: "false"}}, %{gateway: %{upstream_token_refresh_proactive_enabled: "true"}}},
            {%{gateway: %{model_context_window_overrides: "{}"}}, %{gateway: %{model_context_window_overrides: ~s({"gpt-example": 200000})}}}
          ] do
        change_card(view, "gateway", changed)
        assert has_element?(view, "#instance-settings-gateway-status", "Unsaved changes")

        change_card(view, "gateway", original)
        refute has_element?(view, "#instance-settings-gateway-status", "Unsaved changes")
      end
    end
  end

  describe "a change by another owner" do
    test "of a card nobody edited here is shown and kept after another card was saved", %{conn: conn} do
      InstanceSettings.ensure_singleton!()
      {:ok, view, _html} = live(conn, ~p"/admin/system?tab=smtp")
      update_elsewhere(%{"smtp" => %{"host" => "new.smtp.example.com"}})

      open_tab(view, "firewall")
      save_card(view, "ingress", %{ingress: %{max_compressed_body_bytes: "123456"}})
      open_tab(view, "smtp")

      assert has_element?(view, "#instance-settings-smtp-host[value='new.smtp.example.com']")
      refute has_element?(view, "#instance-settings-smtp-status", "Unsaved changes")

      save_card(view, "smtp", %{smtp: %{port: "2526"}})

      assert %{host: "new.smtp.example.com", port: 2526} = InstanceSettings.get!().smtp
    end

    test "can be loaded into the card that could not be saved", %{conn: conn} do
      InstanceSettings.ensure_singleton!()
      {:ok, view, _html} = live(conn, ~p"/admin/system?tab=gateway")
      refute has_element?(view, "#instance-settings-gateway-reload")

      change_card(view, "operator", %{operator: %{login_base_url: "https://draft.example.com"}})
      update_elsewhere(%{"files" => %{"upload_ttl_seconds" => 444}})
      save_card(view, "gateway", %{files: %{upload_ttl_seconds: "888"}})

      assert has_element?(view, "#instance-settings-gateway-status", "Reload this card and retry.")
      assert InstanceSettings.get!().files.upload_ttl_seconds == 444

      view |> element("#instance-settings-gateway-reload") |> render_click()

      assert has_element?(view, "#instance-settings-upload-ttl-seconds[value='444']")
      assert has_element?(view, "#instance-settings-gateway-errors.hidden")
      refute has_element?(view, "#instance-settings-gateway-reload")
      assert has_element?(view, "#instance-settings-operator-login-base-url[value='https://draft.example.com']")

      save_card(view, "gateway", %{files: %{upload_ttl_seconds: "888"}})

      assert InstanceSettings.get!().files.upload_ttl_seconds == 888
    end

    test "can be loaded into the card that saves by itself", %{conn: conn} do
      InstanceSettings.ensure_singleton!()
      {:ok, view, _html} = live(conn, ~p"/admin/system?tab=mcp")
      enabled? = InstanceSettings.get!().mcp.enabled
      update_elsewhere(%{"mcp" => %{"enabled" => not enabled?}})

      change_card(view, "mcp", %{mcp: %{enabled: to_string(enabled?)}})
      view |> element("#instance-settings-mcp-reload") |> render_click()
      assert InstanceSettings.get!().mcp.enabled == not enabled?

      change_card(view, "mcp", %{mcp: %{enabled: to_string(enabled?)}})
      assert InstanceSettings.get!().mcp.enabled == enabled?
    end
  end

  defp update_elsewhere(params) do
    {:ok, _settings} = InstanceSettings.update_system_settings(InstanceSettings.get!(), params)
  end

  defp open_tab(view, tab) do
    view |> element("#system-tab-#{tab}") |> render_click()
  end

  defp save_card(view, group, values) do
    view |> form("#instance-settings-#{group}-form", instance_settings: values) |> render_submit()
  end

  defp change_card(view, group, values) do
    view |> form("#instance-settings-#{group}-form", instance_settings: values) |> render_change()
  end

  # The browser marks a field nobody touched yet.
  defp unused_field(group), do: %{"instance_settings" => %{group => %{"_unused_field" => ""}}}
end
