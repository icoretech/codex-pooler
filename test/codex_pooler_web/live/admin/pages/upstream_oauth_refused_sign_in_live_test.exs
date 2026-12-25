defmodule CodexPoolerWeb.Admin.UpstreamOAuthRefusedSignInLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.FakeOpenAIAuthProvider
  alias CodexPooler.Repo
  alias CodexPooler.TestAppEnv
  alias CodexPooler.Upstreams.Auth.CodexAuth
  alias CodexPooler.Upstreams.Schemas.OAuthFlow

  setup :register_and_log_in_user

  setup do
    TestAppEnv.restore_on_exit(CodexPooler.Upstreams, [])
    TestAppEnv.restore_on_exit(CodexAuth, [])

    Application.put_env(:codex_pooler, CodexPooler.Upstreams,
      upstream_secret_key: Base.encode64(:crypto.hash(:sha256, "test-upstream-secret-key")),
      upstream_secret_key_version: "test-v1"
    )

    {:ok, provider} =
      FakeOpenAIAuthProvider.start_link(%{
        "/api/accounts/deviceauth/usercode" => {200, FakeOpenAIAuthProvider.device_code_response(user_code: "CODE-DENIED", interval: 5, expires_at: DateTime.utc_now() |> DateTime.add(600) |> DateTime.to_iso8601())},
        "/api/accounts/deviceauth/token" => {403, %{"error" => "access_denied"}}
      })

    Application.put_env(:codex_pooler, CodexAuth, issuer: FakeOpenAIAuthProvider.url(provider))
    on_exit(fn -> FakeOpenAIAuthProvider.stop(provider) end)

    pool = pool_fixture()
    %{identity: identity} = upstream_assignment_fixture(pool, %{account_label: "Refused account", identity_status: "reauth_required"})
    %{pool: pool, identity: identity}
  end

  for page <- [:link, :card_relink, :cockpit_relink] do
    @tag page: page
    test "a refused device sign-in ends the #{page} dialog and offers another start", %{conn: conn, page: page} = context do
      {view, prefix} = open_dialog(page, conn, context)
      view |> element("##{prefix}-device-start") |> render_click()
      assert has_element?(view, "##{prefix}-device-code", "CODE-DENIED")

      flow = Repo.one!(OAuthFlow)
      send(view.pid, {poll_message(page), flow.id})
      _ = :sys.get_state(view.pid)

      assert Repo.reload!(flow).status == "failed"
      assert has_element?(view, "##{prefix}-error", "OpenAI denied the OAuth request")
      refute has_element?(view, "##{prefix}-device-code")

      view |> element("##{prefix}-device-start") |> render_click()
      assert has_element?(view, "##{prefix}-device-code", "CODE-DENIED")
      refute has_element?(view, "##{prefix}-error")
      assert Repo.aggregate(OAuthFlow, :count) == 2
    end

    @tag page: page
    test "a refused browser sign-in ends the #{page} dialog and offers another start", %{conn: conn, page: page} = context do
      {view, prefix} = open_dialog(page, conn, context)
      view |> element("##{prefix}-browser-start") |> render_click()
      state = authorization_state(view, prefix)

      submit_callback(view, prefix, %{"state" => state, "error" => "access_denied"})

      assert Repo.one!(OAuthFlow).status == "failed"
      assert has_element?(view, "##{prefix}-error", "OpenAI denied the OAuth request")
      refute has_element?(view, "##{prefix}-callback-form")

      view |> element("##{prefix}-browser-start") |> render_click()
      assert has_element?(view, "##{prefix}-callback-form")
      refute has_element?(view, "##{prefix}-error")
      assert authorization_state(view, prefix) != state
    end

    @tag page: page
    test "a mistaken callback URL keeps the #{page} flow so the right one can still be pasted", %{conn: conn, page: page} = context do
      {view, prefix} = open_dialog(page, conn, context)
      view |> element("##{prefix}-browser-start") |> render_click()
      state = authorization_state(view, prefix)

      submit_callback(view, prefix, %{"state" => "another-state", "code" => "some-code"})

      assert Repo.one!(OAuthFlow).status == "pending"
      assert has_element?(view, "##{prefix}-error", "OAuth callback state does not match a pending flow")
      assert authorization_state(view, prefix) == state
      assert has_element?(view, "##{prefix}-callback-form")
    end
  end

  defp open_dialog(:link, conn, %{pool: pool}) do
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams")
    view |> element("#upstream-page-oauth-link-action") |> render_click()
    view |> element("#oauth-link-start-form") |> render_change(%{"oauth_link" => %{"pool_id" => pool.id}})
    {view, "oauth-link"}
  end

  defp open_dialog(:card_relink, conn, %{identity: identity}) do
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams")
    view |> element("#oauth-relink-upstream-account-#{identity.id}") |> render_click()
    {view, "oauth-link"}
  end

  defp open_dialog(:cockpit_relink, conn, %{identity: identity}) do
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams/#{identity.id}")
    view |> element("#cockpit-oauth-relink-upstream-account-#{identity.id}") |> render_click()
    {view, "oauth-relink"}
  end

  defp poll_message(:cockpit_relink), do: :poll_oauth_relink_device
  defp poll_message(_page), do: :poll_oauth_device

  defp submit_callback(view, prefix, query) do
    params_key = String.replace(prefix, "-", "_")
    url = "http://localhost:1455/auth/callback?" <> URI.encode_query(query)
    view |> element("##{prefix}-callback-form") |> render_submit(%{params_key => %{"callback_url" => url}})
  end

  defp authorization_state(view, prefix) do
    [url] = view |> element("##{prefix}-authorization-open") |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("a") |> LazyHTML.attribute("href")
    url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")
  end
end
