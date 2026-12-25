defmodule CodexPoolerWeb.Admin.SettingsLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  require Ecto.Query

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.{RecoveryCode, Session, TOTPSetting}
  alias CodexPooler.InstanceSettings
  alias CodexPooler.InstanceSettings.Settings
  alias CodexPooler.MCP
  alias CodexPooler.MCP.{OperatorMCPKey, OperatorMCPSettings, ProtocolVersions}
  alias CodexPooler.Repo
  alias CodexPooler.TestAppEnv
  alias CodexPoolerWeb.DateTimeDisplay
  alias CodexPoolerWeb.UserAuth

  import ExUnit.CaptureLog
  import CodexPooler.AccountsFixtures, only: [operator_fixture: 2, valid_user_password: 0]

  setup :register_and_log_in_user

  setup do
    Repo.delete_all(OperatorMCPKey)
    Repo.delete_all(OperatorMCPSettings)
    Repo.delete_all(Settings)
    InstanceSettings.reset_cache_for_test()

    on_exit(fn ->
      InstanceSettings.reset_cache_for_test()
    end)

    :ok
  end

  test "renders settings tabs with appearance controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/settings")

    assert has_element?(view, "#admin-settings-live")
    assert has_element?(view, "#admin-nav-settings[aria-current='page']")
    assert has_element?(view, "#settings-tabs[role='tablist']")
    assert has_element?(view, "#settings-tab-appearance[aria-selected='true']", "Appearance")
    assert has_element?(view, "#settings-tab-account", "Account")
    assert has_element?(view, "#settings-tab-security", "Security")
    assert has_element?(view, "#settings-appearance-panel")
    assert has_element?(view, "#settings-theme-toggle")
    refute has_element?(view, "#system-settings-panel")
    refute has_element?(view, "#instance-settings-form")
    refute has_element?(view, "#instance-settings-gateway")
  end

  test "Chinese settings localize shell navigation and every self-service tab", %{conn: conn} do
    {:ok, view, _html} = live(put_locale(conn, "zh-CN"), ~p"/admin/settings")

    assert has_element?(view, "#admin-nav-upstreams", "上游")
    assert has_element?(view, "#admin-nav-api-keys", "API 密钥")
    assert has_element?(view, "#admin-nav-settings[aria-current='page']", "设置")
    assert has_element?(view, "#settings-page-header h1", "设置")
    assert has_element?(view, "#settings-tab-appearance", "外观")
    assert has_element?(view, "#settings-tab-account", "账号")
    assert has_element?(view, "#settings-tab-security", "安全")
    assert has_element?(view, "#settings-language-row", "用于此账号的所有设备")
    assert has_element?(view, "#settings-language-switcher-form[action='/locale'][method='post']")
    assert has_element?(view, "#settings-language-switcher button[name='locale'][value='auto']", "浏览器默认")
    refute has_element?(view, "form form")

    view |> element("#settings-tab-account") |> render_click()
    assert has_element?(view, "#settings-account-profile-panel", "运营者资料")
    assert has_element?(view, "#settings-account-submit", "保存账号")
    assert has_element?(view, "#settings-mcp-key-empty", "无 MCP 密钥")

    view |> element("#settings-tab-security") |> render_click()
    assert has_element?(view, "#settings-totp-status", "尚未设置 TOTP")
    assert has_element?(view, "#settings-password-submit", "更新密码")
    assert has_element?(view, "#settings-current-session-badge", "当前会话")
  end

  test "Appearance chooser POST persists the operator language and remounts settings", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/admin/settings")
    assert has_element?(view, "#settings-language-switcher-form button[name='locale'][value='zh-CN']", "简体中文")

    conn = post(conn, ~p"/locale", %{"locale" => "zh-CN", "return_to" => "/admin/settings"})

    assert redirected_to(conn) == ~p"/admin/settings"
    assert Accounts.get_user!(user.id).locale == "zh-CN"

    {:ok, remounted, _html} = live(recycle(conn), ~p"/admin/settings")
    assert has_element?(remounted, "#settings-page-header h1", "设置")
    assert has_element?(remounted, "#settings-language-switcher button[value='zh-CN'][aria-current='true']")
    assert has_element?(remounted, "#admin-language-switcher button[value='zh-CN'][aria-current='true']")
  end

  test "instance admins keep self-service settings access", %{scope: scope} do
    %{user: admin, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => "settings-admin@example.com",
        "password_change_required" => "false"
      })

    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => admin.email, "password" => temporary_password})

    admin_conn = log_in_user(build_conn(), admin, token)

    {:ok, view, _html} = live(admin_conn, ~p"/admin/settings?tab=account")

    assert has_element?(view, "#admin-settings-live")
    assert has_element?(view, "#admin-nav-settings[aria-current='page']")
    assert has_element?(view, "#settings-tab-account[aria-selected='true']")
    assert has_element?(view, "#settings-account-form")
    assert has_element?(view, "#settings-mcp-panel")
    refute has_element?(view, "#settings-mcp-global-settings-link")
    refute has_element?(view, "#system-settings-panel")
    refute has_element?(view, "#admin-nav-jobs")
    refute has_element?(view, "#admin-nav-system")
  end

  test "renders account and security tabs through patch params", %{conn: conn, user: user} do
    {:ok, account_view, _html} = live(conn, ~p"/admin/settings?tab=account")

    assert has_element?(account_view, "#settings-tab-account[aria-selected='true']")
    assert has_element?(account_view, "#settings-account-panel")
    assert has_element?(account_view, "#settings-account-form")
    assert has_element?(account_view, "#settings-account-email[value='#{user.email}']")
    assert has_element?(account_view, "#settings-account-display-name")
    assert has_element?(account_view, "#settings-account-datetime-format")
    assert has_element?(account_view, "#settings-account-timezone")

    account_view |> element("#settings-tab-security") |> render_click()
    assert_patch(account_view, ~p"/admin/settings?tab=security")
    security_view = account_view
    refute has_element?(security_view, "#settings-tab-account[aria-selected='true']")

    assert has_element?(security_view, "#settings-tab-security[aria-selected='true']")
    assert has_element?(security_view, "#settings-security-panel")
    assert has_element?(security_view, "#settings-totp-status", "TOTP not set up")
    assert has_element?(security_view, "#settings-enable-totp")
    assert has_element?(security_view, "#settings-password-form")
    assert has_element?(security_view, "#settings-current-password")
    assert has_element?(security_view, "#settings-new-password")
    assert has_element?(security_view, "#settings-new-password-confirmation")
    assert has_element?(security_view, "#settings-session-panel")
    assert has_element?(security_view, "#settings-session-list")
    assert has_element?(security_view, "#settings-current-session-badge", "This session")
  end

  test "updates the signed-in operator identity", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")

    view
    |> element("#settings-account-form")
    |> render_submit(%{
      "user" => %{
        "email" => " Updated.Owner@Example.COM ",
        "display_name" => "Updated Owner"
      }
    })

    updated = Accounts.get_user!(user.id)
    assert updated.email == "updated.owner@example.com"
    assert updated.display_name == "Updated Owner"
    assert has_element?(view, "#settings-account-email[value='updated.owner@example.com']")
    assert has_element?(view, "#admin-sidebar-operator-label", "Updated Owner")
  end

  test "renders datetime preference selects from the shared formatter options", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/admin/settings?tab=account")

    assert has_element?(view, "#settings-account-datetime-format")
    assert has_element?(view, "#settings-account-timezone")

    assert select_options(html, "settings-account-datetime-format") ==
             DateTimeDisplay.format_options()

    timezone_options = DateTimeDisplay.timezone_options()
    assert select_options(html, "settings-account-timezone") == timezone_options
    assert List.first(timezone_options) == {"Etc/UTC", "Etc/UTC"}
    assert {"Europe/Rome", "Europe/Rome"} in timezone_options
  end

  @tag slow: "saves real operator display preferences and remounts the page to verify persistence"
  test "saves datetime preferences through the account form and reloads selected", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")

    html =
      view
      |> element("#settings-account-form")
      |> render_submit(%{
        "user" => %{
          "email" => user.email,
          "display_name" => user.display_name,
          "datetime_format" => "long",
          "timezone" => "Europe/Rome"
        }
      })

    assert html =~ "Account settings updated"

    updated = Accounts.get_user!(user.id)
    assert updated.datetime_format == "long"
    assert updated.timezone == "Europe/Rome"
    assert has_element?(view, "#settings-account-datetime-format option[selected][value='long']")
    assert has_element?(view, "#settings-account-timezone option[selected][value='Europe/Rome']")

    {:ok, remounted_view, _html} = live(conn, ~p"/admin/settings?tab=account")

    assert has_element?(
             remounted_view,
             "#settings-account-datetime-format option[selected][value='long']"
           )

    assert has_element?(
             remounted_view,
             "#settings-account-timezone option[selected][value='Europe/Rome']"
           )
  end

  test "rejects forged datetime preference values without persisting", %{conn: conn, user: user} do
    assert {:ok, _updated} =
             Accounts.update_current_operator_profile(user, %{
               "email" => user.email,
               "display_name" => user.display_name,
               "datetime_format" => "short",
               "timezone" => "Europe/Rome"
             })

    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")

    html =
      view
      |> element("#settings-account-form")
      |> render_submit(%{
        "user" => %{
          "email" => user.email,
          "display_name" => user.display_name,
          "datetime_format" => "custom",
          "timezone" => "Europe/NotAZone"
        }
      })

    assert html =~ "is invalid"
    assert html =~ "must be a valid IANA time zone"

    reloaded = Accounts.get_user!(user.id)
    assert reloaded.datetime_format == "short"
    assert reloaded.timezone == "Europe/Rome"
  end

  test "renders account MCP setup panel with gate status and safe setup instructions", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")

    assert has_element?(view, "#settings-mcp-panel", "MCP access")
    assert has_element?(view, "#settings-mcp-global-status", "Global MCP service disabled")
    assert has_element?(view, "#settings-mcp-account-status", "Disabled for this operator")
    assert has_element?(view, "#settings-mcp-global-settings-link", "Open system settings")
    assert has_element?(view, "#settings-mcp-toggle-form")
    assert has_element?(view, "#settings-mcp-enabled-toggle")
    assert has_element?(view, "#settings-mcp-key-list")
    assert has_element?(view, "#settings-mcp-create-form")
    assert has_element?(view, "#settings-mcp-create-label")
    assert has_element?(view, "#settings-mcp-endpoint", "/mcp")
    assert has_element?(view, "#settings-mcp-panel", "Preferred protocol")
    assert has_element?(view, "#settings-mcp-protocol", ProtocolVersions.current())
    assert has_element?(view, "#settings-mcp-auth-shape", "Authorization: Bearer <MCP token>")

    assert has_element?(
             view,
             "#settings-mcp-origin-policy",
             "Absent Origin headers from CLI clients are accepted"
           )

    assert has_element?(view, "#settings-mcp-usage-warning", "Usage is not tracked per key")
  end

  test "an owner reaches the MCP system settings from the global gate", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")

    {:ok, system_view, _html} =
      view
      |> element("#settings-mcp-global-settings-link")
      |> render_click()
      |> follow_redirect(conn)

    assert has_element?(system_view, "#instance-settings-mcp-form")
  end

  @tag slow: "creates a real operator credential and remounts the settings page to prove the raw secret is shown only once"
  test "creates MCP key and reveals raw token only for the create result", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")

    created_html =
      view
      |> element("#settings-mcp-create-form")
      |> render_submit(%{"mcp_key" => %{"label" => "Desktop MCP"}})

    [raw_token] = Regex.run(~r/mcp-cxp-[0-9a-f]{12}-[A-Za-z0-9_-]+/, created_html)
    assert has_element?(view, "#settings-mcp-created-token-dialog")
    assert has_element?(view, "#settings-mcp-created-token-value", raw_token)
    # A click beside the dialog, or Escape, must not discard a value that is shown only once.
    refute has_element?(view, "#settings-mcp-created-token-dialog .modal-backdrop button")
    assert has_element?(view, "#settings-mcp-key-list", "Desktop MCP")

    close_html =
      view
      |> element("#settings-mcp-created-token-close")
      |> render_click()

    refute close_html =~ raw_token

    {:ok, remounted_view, remounted_html} = live(conn, ~p"/admin/settings?tab=account")
    assert has_element?(remounted_view, "#settings-mcp-key-list", "Desktop MCP")
    refute remounted_html =~ raw_token
  end

  @tag slow: "mounts authenticated settings and updates an actual credential while checking its secret is never rendered"
  test "renames MCP key without re-revealing raw token", %{conn: conn, user: user} do
    {:ok, %{key: key, raw_token: raw_token}} =
      MCP.create_operator_token(user, %{label: "Old MCP"})

    {:ok, view, html} = live(conn, ~p"/admin/settings?tab=account")
    refute html =~ raw_token

    rename_html =
      view
      |> element("#settings-mcp-key-#{key.id}-rename-form")
      |> render_submit(%{"mcp_key" => %{"id" => key.id, "label" => "Renamed MCP"}})

    assert Repo.reload!(key).label == "Renamed MCP"
    assert has_element?(view, "#settings-mcp-key-row-#{key.id}", "Renamed MCP")
    refute rename_html =~ raw_token
  end

  test "deletes MCP key permanently after exact confirmation copy", %{conn: conn, user: user} do
    enable_global_mcp!()
    assert {:ok, _settings} = MCP.set_operator_mcp_enabled(user, true)

    {:ok, %{key: key, raw_token: raw_token}} =
      MCP.create_operator_token(user, %{label: "Delete MCP"})

    assert {:ok, _auth} = MCP.authenticate_token(raw_token)

    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")

    dialog_html =
      view
      |> element("#settings-mcp-key-#{key.id}-delete")
      |> render_click()

    # The consequence is stated once, in the dialog header. It used to appear
    # verbatim twice - description and warning alert - and the alert is gone.
    assert dialog_html =~ "start failing immediately"
    assert has_element?(view, "#settings-mcp-delete-dialog", key.label)
    assert has_element?(view, "#settings-mcp-delete-dialog", key.key_prefix)

    view
    |> element("#settings-mcp-delete-form")
    |> render_submit(%{"mcp_key_delete" => %{"id" => key.id}})

    refute Repo.get(OperatorMCPKey, key.id)
    assert {:error, %{code: :mcp_token_missing}} = MCP.authenticate_token(raw_token)
    refute has_element?(view, "#settings-mcp-key-row-#{key.id}")
  end

  test "operator MCP toggle preserves keys while disabling valid clients", %{
    conn: conn,
    user: user
  } do
    enable_global_mcp!()

    {:ok, %{key: key, raw_token: raw_token}} =
      MCP.create_operator_token(user, %{label: "Toggle MCP"})

    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=account")
    assert has_element?(view, "#settings-mcp-key-row-#{key.id}", "Toggle MCP")
    assert {:error, %{code: :mcp_account_disabled}} = MCP.authenticate_token(raw_token)

    enable_html =
      view
      |> element("#settings-mcp-toggle-form")
      |> render_submit(%{"mcp_account" => %{"enabled" => "true"}})

    assert enable_html =~ "MCP enabled for this operator"
    assert has_element?(view, "#settings-mcp-account-status", "Enabled for this operator")
    assert {:ok, _auth} = MCP.authenticate_token(raw_token)

    disable_html =
      view
      |> element("#settings-mcp-toggle-form")
      |> render_submit(%{"mcp_account" => %{"enabled" => "false"}})

    assert disable_html =~ "MCP disabled for this operator"
    assert has_element?(view, "#settings-mcp-key-row-#{key.id}", "Toggle MCP")
    assert {:error, %{code: :mcp_account_disabled}} = MCP.authenticate_token(raw_token)
  end

  describe "setting up TOTP" do
    test "stores nothing until a code from the app is accepted", %{conn: conn, user: user} do
      view = open_totp_setup(conn)
      secret = shown_totp_secret(view)

      assert has_element?(view, "#settings-totp-setup-tools[data-otpauth-uri*='#{secret}']")
      assert has_element?(view, "#settings-totp-secret-copy[data-copy-text='#{secret}']")
      assert has_element?(view, "#settings-totp-status", "TOTP not set up")
      refute has_element?(view, "#settings-enable-totp")
      refute has_element?(view, "#settings-totp-recovery-codes")
      assert_no_totp_stored(user)

      # Leaving here, or losing the connection, starts over and claims nothing.
      {:ok, returned, _html} = live(conn, ~p"/admin/settings?tab=security")
      assert has_element?(returned, "#settings-totp-status", "TOTP not set up")
      assert has_element?(returned, "#settings-enable-totp")
      refute has_element?(returned, "#settings-totp-setup")
      assert {:ok, _login} = Accounts.login_user(%{"email" => user.email, "password" => valid_user_password()})
    end

    test "a wrong code says so and keeps the same secret, the right one shows the recovery codes once", %{conn: conn, user: user} do
      view = open_totp_setup(conn)
      secret = shown_totp_secret(view)
      right = Accounts.current_totp_code(secret)
      wrong = if String.starts_with?(right, "0"), do: "1" <> String.slice(right, 1..5), else: "0" <> String.slice(right, 1..5)

      html = submit_totp_code(view, wrong)
      assert has_element?(view, "#settings-totp-form", "This code is not valid. Enter the one your app shows now.")
      assert shown_totp_secret(view) == secret
      refute html =~ wrong
      assert has_element?(view, "#settings-totp-status", "TOTP not set up")
      assert_no_totp_stored(user)

      # Apps show the code in two groups, and some copy it that way.
      right = Accounts.current_totp_code(secret)
      submit_totp_code(view, String.slice(right, 0..2) <> " " <> String.slice(right, 3..5))

      assert Repo.get_by!(TOTPSetting, user_id: user.id).status == "active"
      assert has_element?(view, "#settings-totp-status", "TOTP enabled")
      refute has_element?(view, "#settings-totp-setup")
      refute render(view) =~ secret
      codes = shown_recovery_codes(view)
      assert length(codes) == 10
      assert has_element?(view, "#settings-totp-recovery-download[href*='#{hd(codes)}']")

      credentials = %{"email" => user.email, "password" => valid_user_password()}
      assert Accounts.login_user(Map.put(credentials, "totp_code", right)) == {:error, :invalid_totp_code}
      assert {:ok, _login} = Accounts.login_user(Map.put(credentials, "recovery_code", hd(codes)))

      {:ok, _remounted, remounted_html} = live(conn, ~p"/admin/settings?tab=security")
      for code <- codes, do: refute(remounted_html =~ code)

      # A cancel sent before the answer arrived does not take the codes away; Done does.
      render_click(view, "cancel_totp_setup")
      assert shown_recovery_codes(view) == codes
      view |> element("#settings-totp-recovery-done") |> render_click()
      refute has_element?(view, "#settings-totp-recovery")
      assert has_element?(view, "#settings-totp-status", "TOTP enabled")
    end

    test "cancel drops the secret, and the next setup gets another one", %{conn: conn, user: user} do
      view = open_totp_setup(conn)
      secret = shown_totp_secret(view)

      view |> element("#settings-totp-cancel") |> render_click()
      refute has_element?(view, "#settings-totp-setup")
      refute render(view) =~ secret
      render_submit(view, "confirm_totp_setup", %{"totp_code" => Accounts.current_totp_code(secret)})
      assert_no_totp_stored(user)

      view |> element("#settings-enable-totp") |> render_click()
      second_secret = shown_totp_secret(view)
      refute second_secret == secret

      # The second click of a double click does not replace the secret just scanned.
      render_click(view, "start_totp_setup")
      assert shown_totp_secret(view) == second_secret
    end

    test "a setup finished in another window is reported and this one is dropped", %{conn: conn, user: user} do
      stale = open_totp_setup(conn)
      {:ok, idle, _html} = live(conn, ~p"/admin/settings?tab=security")
      fresh = open_totp_setup(conn)
      submit_totp_code(fresh, Accounts.current_totp_code(shown_totp_secret(fresh)))
      before_setting = Repo.get_by!(TOTPSetting, user_id: user.id)
      before_codes = Repo.all(Ecto.Query.from(c in RecoveryCode, where: c.user_id == ^user.id, order_by: c.id))

      html = submit_totp_code(stale, Accounts.current_totp_code(shown_totp_secret(stale)))
      assert html =~ "TOTP was already turned on in another window."
      assert idle |> element("#settings-enable-totp") |> render_click() =~ "TOTP is already enabled"

      for view <- [stale, idle] do
        assert has_element?(view, "#settings-totp-status", "TOTP enabled")
        refute has_element?(view, "#settings-enable-totp")
        refute has_element?(view, "#settings-totp-setup")
        refute has_element?(view, "#settings-totp-recovery")
      end

      unchanged_setting? = Repo.get_by!(TOTPSetting, user_id: user.id) == before_setting
      unchanged_codes? = Repo.all(Ecto.Query.from(c in RecoveryCode, where: c.user_id == ^user.id, order_by: c.id)) == before_codes
      assert unchanged_setting?
      assert unchanged_codes?
    end

    test "a page whose session was revoked cannot turn TOTP on", %{conn: conn, user: user} do
      view = open_totp_setup(conn)
      # The message that signs the page out is still on its way.
      Repo.update_all(Ecto.Query.from(s in Session, where: s.user_id == ^user.id), set: [status: "revoked", revoked_at: DateTime.utc_now()])

      submit_totp_code(view, Accounts.current_totp_code(shown_totp_secret(view)))

      assert_redirect(view, ~p"/login")
      assert_no_totp_stored(user)
    end

    test "neither the page state nor a crash report shows the secret or a code", %{conn: conn, user: user} do
      Process.flag(:trap_exit, true)
      view = open_totp_setup(conn)
      secret = shown_totp_secret(view)
      code = Accounts.current_totp_code(secret)
      refute inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity) =~ secret

      # An unusable encryption key makes the page crash while it holds both.
      config = TestAppEnv.restore_on_exit(Accounts)
      Application.put_env(:codex_pooler, Accounts, Keyword.put(config, :totp_encryption_key, "unusable"))

      log =
        capture_log(fn ->
          monitor = Process.monitor(view.pid)
          catch_exit(submit_totp_code(view, code))
          assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 5_000
        end)

      assert log =~ "confirm_totp_setup"
      refute log =~ secret
      refute log =~ code
      Application.put_env(:codex_pooler, Accounts, config)
      assert_no_totp_stored(user)

      view = open_totp_setup(conn)
      submit_totp_code(view, Accounts.current_totp_code(shown_totp_secret(view)))
      codes = shown_recovery_codes(view)
      state = inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)
      for code <- codes, do: refute(state =~ code)
    end

    test "is available in Chinese", %{conn: conn} do
      view = open_totp_setup(put_locale(conn, "zh-CN"))
      submit_totp_code(view, "000")

      assert has_element?(view, "#settings-totp-submit", "启用 TOTP")
      assert has_element?(view, "#settings-totp-form", "验证码无效")
    end
  end

  defp open_totp_setup(conn) do
    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=security")
    view |> element("#settings-enable-totp") |> render_click()
    view
  end

  defp submit_totp_code(view, code) do
    view |> form("#settings-totp-form", %{"totp_code" => code}) |> render_submit()
  end

  defp shown_totp_secret(view), do: view |> element("#settings-totp-secret") |> render() |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  defp shown_recovery_codes(view) do
    view
    |> element("#settings-totp-recovery-codes")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("li")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp assert_no_totp_stored(user) do
    refute Repo.get_by(TOTPSetting, user_id: user.id)
    refute Repo.get_by(RecoveryCode, user_id: user.id)
  end

  test "changes the signed-in operator password from the security tab", %{
    conn: conn,
    user: user
  } do
    current_token = get_session(conn, :user_token)

    assert {:ok, %{token: parallel_token}} =
             Accounts.login_user(%{"email" => user.email, "password" => valid_user_password()})

    Phoenix.PubSub.subscribe(
      CodexPooler.PubSub,
      UserAuth.user_sessions_topic(user.id)
    )

    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=security")

    html =
      view
      |> element("#settings-password-form")
      |> render_submit(%{
        "user" => %{
          "current_password" => valid_user_password(),
          "new_password" => "new-settings-pass-456",
          "new_password_confirmation" => "new-settings-pass-456"
        }
      })

    assert html =~ "Password updated"
    refute Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    assert Accounts.get_user_by_email_and_password(user.email, "new-settings-pass-456")
    assert Accounts.get_user_by_session_token(current_token)
    refute Accounts.get_user_by_session_token(parallel_token)

    assert_receive {:disconnect_user_sessions, %{user_id: user_id, except_live_socket_id: except_live_socket_id}}

    assert user_id == user.id
    assert except_live_socket_id == UserAuth.live_socket_id_for_token(current_token)
  end

  test "rejects password changes without the current password and confirmation", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=security")

    mismatch_html =
      view
      |> element("#settings-password-form")
      |> render_submit(%{
        "user" => %{
          "current_password" => valid_user_password(),
          "new_password" => "new-settings-pass-456",
          "new_password_confirmation" => "different-settings-pass-456"
        }
      })

    assert mismatch_html =~ "Passwords do not match."

    wrong_current_html =
      view
      |> element("#settings-password-form")
      |> render_submit(%{
        "user" => %{
          "current_password" => "wrong-password",
          "new_password" => "new-settings-pass-456",
          "new_password_confirmation" => "new-settings-pass-456"
        }
      })

    assert wrong_current_html =~ "Current password is incorrect."
    assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    refute Accounts.get_user_by_email_and_password(user.email, "new-settings-pass-456")
  end

  test "renders active browser sessions and logs out other sessions", %{conn: conn, user: user} do
    Accounts.delete_user_session_token(get_session(conn, :user_token))

    assert {:ok, %{token: current_token}} =
             Accounts.login_user(
               %{"email" => user.email, "password" => valid_user_password()},
               %{
                 user_agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Codex",
                 ip_address: "198.51.100.20"
               }
             )

    conn = log_in_user(build_conn(), user, current_token)

    assert {:ok, %{token: parallel_token}} =
             Accounts.login_user(
               %{"email" => user.email, "password" => valid_user_password()},
               %{
                 user_agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:150.0) Gecko/20100101 Firefox/150.0",
                 ip_address: "203.0.113.55"
               }
             )

    Phoenix.PubSub.subscribe(
      CodexPooler.PubSub,
      UserAuth.user_sessions_topic(user.id)
    )

    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=security")

    assert has_element?(view, "#settings-session-panel", "Browser sessions")
    assert has_element?(view, "#settings-session-list li", "This session")
    assert has_element?(view, "#settings-session-list li", "198.51.100.20")
    assert has_element?(view, "#settings-session-list li", "203.0.113.55")
    assert has_element?(view, "#settings-session-list li[data-session-device='desktop']")
    assert has_element?(view, "#settings-session-list li", "Firefox/150.0")
    assert has_element?(view, "#settings-logout-other-sessions")

    html =
      view
      |> element("#settings-logout-other-sessions")
      |> render_click()

    assert html =~ "Other sessions signed out"
    assert Accounts.get_user_by_session_token(current_token)
    refute Accounts.get_user_by_session_token(parallel_token)
    refute has_element?(view, "#settings-session-list li", "Firefox/150.0")

    assert_receive {:disconnect_user_sessions, %{user_id: user_id, except_live_socket_id: except_live_socket_id}}

    assert user_id == user.id
    assert except_live_socket_id == UserAuth.live_socket_id_for_token(current_token)
  end

  test "logs out one selected browser session", %{conn: conn, user: user} do
    current_token = get_session(conn, :user_token)

    assert {:ok, %{token: other_token}} =
             Accounts.login_user(
               %{"email" => user.email, "password" => valid_user_password()},
               %{user_agent: "Other Browser", ip_address: "203.0.113.60"}
             )

    other_session_id = Accounts.session_id_for_token(other_token)

    other_session =
      user
      |> Accounts.list_user_sessions(current_token)
      |> Enum.find(&(&1.id == other_session_id))

    assert other_session

    Phoenix.PubSub.subscribe(CodexPooler.PubSub, UserAuth.user_sessions_topic(user.id))

    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=security")

    html =
      view
      |> element("#settings-session-revoke-#{other_session.id}")
      |> render_click()

    assert html =~ "Browser session signed out"
    assert Accounts.get_user_by_session_token(current_token)
    refute Accounts.get_user_by_session_token(other_token)
    refute has_element?(view, "#settings-session-#{other_session.id}")

    assert_receive {:disconnect_user_sessions, %{user_id: user_id, session_id: session_id}}
    assert user_id == user.id
    assert session_id == other_session.id
  end

  test "signing out the current browser session redirects to login", %{conn: conn, user: user} do
    current_token = get_session(conn, :user_token)

    [current_session] =
      user
      |> Accounts.list_user_sessions(current_token)
      |> Enum.filter(& &1.current?)

    {:ok, view, _html} = live(conn, ~p"/admin/settings?tab=security")

    view
    |> element("#settings-session-revoke-#{current_session.id}")
    |> render_click()

    refute Accounts.get_user_by_session_token(current_token)
    assert_redirect(view, ~p"/login")
  end

  defp select_options(html, select_id) do
    select_id = Regex.escape(select_id)

    assert [_, select_html] =
             Regex.run(~r/<select[^>]*id="#{select_id}"[^>]*>(.*?)<\/select>/s, html)

    ~r/<option(?:\s+[^>]*)*\svalue="([^"]*)"[^>]*>(.*?)<\/option>/s
    |> Regex.scan(select_html)
    |> Enum.map(fn [_option, value, label] -> {label, value} end)
  end

  defp enable_global_mcp! do
    settings = InstanceSettings.ensure_singleton!()

    assert {:ok, updated} =
             InstanceSettings.update_system_settings(settings, %{"mcp" => %{"enabled" => true}})

    updated
  end
end
