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

  defp change_card(view, group, values) do
    view |> form("#instance-settings-#{group}-form", instance_settings: values) |> render_change()
  end

  # The browser marks a field nobody touched yet.
  defp unused_field(group), do: %{"instance_settings" => %{group => %{"_unused_field" => ""}}}
end
