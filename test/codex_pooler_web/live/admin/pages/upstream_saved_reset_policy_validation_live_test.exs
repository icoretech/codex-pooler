defmodule CodexPoolerWeb.Admin.UpstreamSavedResetPolicyValidationLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Repo

  setup :register_and_log_in_user

  setup do
    %{identity: identity} = upstream_assignment_fixture(pool_fixture(), %{account_label: "Policy account"})

    identity =
      identity
      |> Ecto.Changeset.change(saved_reset_auto_redeem_enabled: true, saved_reset_auto_redeem_min_blocked_minutes: 240, saved_reset_auto_redeem_keep_credits: 3, saved_reset_auto_redeem_quota_threshold_percent: 80)
      |> Repo.update!()

    %{identity: identity}
  end

  # A number field can be emptied in every browser, and its minimum and maximum only
  # bind a browser that checks them.
  for page <- [:list, :cockpit], {field, value, message} <- [{"min_blocked_minutes", "", "can't be blank"}, {"keep_credits", "", "can't be blank"}, {"quota_threshold_percent", "", "can't be blank"}, {"quota_threshold_percent", "250", "must be less than or equal to 100"}] do
    @tag page: page, field: field, value: value, message: message
    test "the #{page} policy form refuses #{field} #{inspect(value)} instead of saving another number", %{conn: conn, identity: identity} = context do
      view = open_policy(conn, context.page, identity)

      params = %{
        "auto_redeem_enabled" => "true",
        "trigger_mode" => "threshold",
        "quota_threshold_percent" => "80",
        "min_blocked_minutes" => "240",
        "keep_credits" => "3"
      }

      view |> element("#saved-reset-policy-form") |> render_submit(%{"saved_reset_policy" => Map.put(params, context.field, context.value)})

      refute has_element?(view, "#flash-info", "Saved reset policy updated")
      assert has_element?(view, "#saved-reset-policy-form", context.message)
      stored = Repo.reload!(identity)
      assert stored.saved_reset_auto_redeem_min_blocked_minutes == 240
      assert stored.saved_reset_auto_redeem_keep_credits == 3
      assert stored.saved_reset_auto_redeem_quota_threshold_percent == 80

      view |> element("#saved-reset-policy-form") |> render_submit(%{"saved_reset_policy" => %{params | "keep_credits" => "1"}})
      assert has_element?(view, "#flash-info", "Saved reset policy updated")
      assert Repo.reload!(identity).saved_reset_auto_redeem_keep_credits == 1
    end
  end

  defp open_policy(conn, :list, identity) do
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams")
    view |> element("#saved-reset-policy-upstream-account-#{identity.id}") |> render_click()
    view
  end

  defp open_policy(conn, :cockpit, identity) do
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams/#{identity.id}")
    view
  end
end
