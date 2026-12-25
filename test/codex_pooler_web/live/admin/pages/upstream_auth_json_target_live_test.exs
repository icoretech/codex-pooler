defmodule CodexPoolerWeb.Admin.UpstreamAuthJsonTargetLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Schemas.{PoolUpstreamAssignment, UpstreamIdentity}

  setup :register_and_log_in_user

  setup do
    pool = pool_fixture(%{name: "Alpha Pool"})

    _broken_account =
      upstream_assignment_fixture(pool, %{
        account_label: "Broken account",
        chatgpt_account_id: "acct_replace_target",
        identity_status: "reauth_required",
        identity_metadata: %{"token_refresh" => %{"status" => "failed"}}
      })

    %{pool: pool}
  end

  describe "importing a new account" do
    test "asks for the Pool instead of taking the first one", %{conn: conn} do
      other_pool = pool_fixture(%{name: "Beta Pool"})
      {:ok, view, _html} = live(conn, ~p"/admin/upstreams")
      view |> element("#upstream-page-import-auth-json-action") |> render_click()

      submit_auth_json(view, "acct_new_account")

      assert has_element?(view, "#auth-json-import-errors", "must select an active Pool")
      assert Repo.aggregate(UpstreamIdentity, :count) == 1

      submit_auth_json(view, "acct_new_account", other_pool.id)

      imported = Repo.get_by!(UpstreamIdentity, chatgpt_account_id: "acct_new_account")
      assert Repo.get_by!(PoolUpstreamAssignment, upstream_identity_id: imported.id).pool_id == other_pool.id
    end

    test "keeps the only Pool selected", %{conn: conn, pool: pool} do
      {:ok, view, _html} = live(conn, ~p"/admin/upstreams")
      view |> element("#upstream-page-import-auth-json-action") |> render_click()
      submit_auth_json(view, "acct_new_account")

      imported = Repo.get_by!(UpstreamIdentity, chatgpt_account_id: "acct_new_account")
      assert Repo.get_by!(PoolUpstreamAssignment, upstream_identity_id: imported.id).pool_id == pool.id
    end
  end

  defp submit_auth_json(view, account_id), do: submit_auth_json(view, account_id, shown_pool_id(view))

  defp submit_auth_json(view, account_id, pool_id) do
    view |> element("#auth-json-import-form") |> render_submit(%{"auth_json" => %{"content" => auth_json(account_id), "pool_id" => pool_id}})
  end

  # A browser sends the selected option of a select, or its first one when none is selected.
  defp shown_pool_id(view) do
    options = view |> element("#auth_json_pool_id") |> render() |> LazyHTML.from_fragment()

    [pool_id | _] = LazyHTML.attribute(LazyHTML.query(options, "option[selected]"), "value") ++ LazyHTML.attribute(LazyHTML.query(options, "option"), "value")
    pool_id
  end

  defp auth_json(account_id) do
    CodexPooler.JSON.encode!(%{
      "auth_mode" => "chatgpt",
      "tokens" => %{
        "access_token" => jwt(%{"exp" => DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_unix()}),
        "refresh_token" => "synthetic-refresh-#{account_id}",
        "account_id" => account_id,
        "id_token" => jwt(%{"email" => "#{account_id}@example.com", "https://api.openai.com/auth" => %{"chatgpt_account_id" => account_id, "chatgpt_plan_type" => "pro"}})
      }
    })
  end

  defp jwt(claims), do: Enum.map_join([%{"alg" => "none"}, claims], ".", &Base.url_encode64(CodexPooler.JSON.encode!(&1), padding: false)) <> ".c2ln"
end
