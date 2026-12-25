defmodule CodexPoolerWeb.AuthControllerTest do
  use CodexPoolerWeb.ConnCase, async: false

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.{Session, User}
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Repo

  import Phoenix.LiveViewTest
  import CodexPooler.AccountsFixtures

  @remember_cookie "_codex_pooler_remember_device"

  setup do
    reset_bootstrap_state_fixture!()
    :ok
  end

  test "bootstrap reset restores the pending auth surface after a completed owner", %{conn: conn} do
    bootstrap_owner_fixture(%{"email" => "completed-owner@example.com"})
    refute Accounts.bootstrap_pending?()

    reset_bootstrap_state_fixture!()

    assert Accounts.bootstrap_pending?()
    assert html_response(get(conn, ~p"/bootstrap"), 200) =~ ~s(id="bootstrap-form")
    assert redirected_to(get(build_conn(), ~p"/login")) == ~p"/bootstrap"
  end

  test "bootstrap and login pages expose stable form selectors", %{conn: conn} do
    conn = get(conn, ~p"/bootstrap")
    bootstrap_html = html_response(conn, 200)

    assert bootstrap_html =~ ~s(id="bootstrap-form")
    assert bootstrap_html =~ ~s(name="user[email]")

    post(conn, ~p"/bootstrap", %{
      "user" => valid_bootstrap_attributes(%{"email" => "owner@example.com"})
    })

    conn = get(build_conn(), ~p"/login")
    login_html = html_response(conn, 200)

    assert login_html =~ ~s(id="login-form")
    assert login_html =~ ~s(name="user[email]")
    assert login_html =~ ~s(name="user[password]")
    assert [_] = login_html |> LazyHTML.from_document() |> LazyHTML.query("#user_remember_device[type=checkbox]:not([checked])") |> Enum.to_list()
    refute login_html =~ ~s(name="user[totp_code]")
    refute login_html =~ ~s(name="user[recovery_code]")
  end

  test "Chinese locale translates the login entry surface", %{conn: conn} do
    bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    html =
      conn
      |> put_locale("zh-CN")
      |> get(~p"/login")
      |> html_response(200)

    assert html =~ "记住此设备"
    assert html =~ "登录"
    assert html =~ "电子邮件"
  end

  test "public auth pages render specific document titles", %{conn: conn} do
    conn = get(conn, ~p"/bootstrap")
    assert extracted_page_title(html_response(conn, 200)) == "Bootstrap - Codex Pooler"

    %{user: user, token: token} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    conn = get(build_conn(), ~p"/login")
    assert extracted_page_title(html_response(conn, 200)) == "Sign in - Codex Pooler"

    user = update_user(user, %{password_change_required: true})
    conn = build_conn() |> log_in_user(user, token) |> get(~p"/password/change-required")

    assert extracted_page_title(html_response(conn, 200)) ==
             "Choose a private password - Codex Pooler"
  end

  test "Chinese locale translates the bootstrap entry surface", %{conn: conn} do
    html =
      conn
      |> put_locale("zh-CN")
      |> get(~p"/bootstrap")
      |> html_response(200)

    assert html =~ "引导设置"
    assert html =~ "创建所有者"
  end

  test "invalid login redirects back with the shared safe error alert", %{conn: conn} do
    bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    conn =
      post(conn, ~p"/login", %{
        "user" => %{"email" => "owner@example.com", "password" => "wrong-password"}
      })

    assert redirected_to(conn) == ~p"/login"

    conn = conn |> recycle() |> get(~p"/login")
    html = html_response(conn, 200)

    assert html =~ ~s(id="flash-error")
    assert html =~ ~s(role="alert")
    assert html =~ "Invalid email or password."
    refute html =~ "wrong-password"
  end

  test "bootstrap form creates owner session and second bootstrap redirects to login", %{
    conn: conn
  } do
    conn =
      post(conn, ~p"/bootstrap", %{
        "user" => valid_bootstrap_attributes(%{"email" => "owner@example.com"})
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    assert get_session(conn, :user_token)

    retry =
      post(build_conn(), ~p"/bootstrap", %{
        "user" => valid_bootstrap_attributes(%{"email" => "second@example.com"})
      })

    assert redirected_to(retry) == ~p"/login"
  end

  test "bootstrap ignores stale return_to and lands on pools", %{conn: conn} do
    conn =
      conn
      |> init_test_session(%{user_return_to: "/admin/upstreams"})
      |> post(~p"/bootstrap", %{
        "user" => valid_bootstrap_attributes(%{"email" => "owner@example.com"})
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    assert get_session(conn, :user_token)
  end

  test "login/logout and optional session probe use DB-backed sessions", %{conn: conn} do
    bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    anonymous = get(conn, ~p"/session?optional=1")
    assert json_response(anonymous, 200) == %{"authenticated" => false, "status" => "ok"}

    conn =
      post(conn, ~p"/login", %{
        "user" => %{"email" => "owner@example.com", "password" => valid_user_password()}
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    assert token = get_session(conn, :user_token)
    assert Accounts.get_user_by_session_token(token)

    refute conn.resp_cookies[@remember_cookie]
    refute conn.resp_cookies["_codex_pooler_key"][:max_age]

    authed = get(conn, ~p"/session?optional=1")

    assert %{"authenticated" => true, "user" => %{"email" => "owner@example.com"}} =
             json_response(authed, 200)

    conn = delete(conn, ~p"/logout")
    assert redirected_to(conn) == ~p"/login"
    refute Accounts.get_user_by_session_token(token)
  end

  test "a remembered browser restores the same session and logout invalidates its saved cookie" do
    %{user: user} = bootstrap_owner_fixture()
    conn = post(build_conn(), "https://www.example.com/login", %{"user" => %{"email" => user.email, "password" => valid_user_password(), "remember_device" => "true"}})
    token = get_session(conn, :user_token)
    session = Repo.get!(Session, Accounts.session_id_for_token(token))
    cookie = conn.resp_cookies[@remember_cookie]
    assert %{secure: true, http_only: true, same_site: "Lax", path: "/"} = Map.drop(cookie, [:value])
    assert cookie.max_age > 0 and cookie.max_age <= DateTime.diff(session.expires_at, session.created_at)

    # A new browser process has only its persistent cookie, not the Plug session or CSRF token.
    restart = fn -> put_req_cookie(build_conn(), @remember_cookie, cookie.value) end
    restored = get(restart.(), ~p"/session")
    assert json_response(restored, 200)["user"]["id"] == user.id
    assert get_session(restored, :user_token) == token
    assert get_session(restored, :live_socket_id) == CodexPoolerWeb.UserAuth.live_socket_id_for_token(token)
    refute restored.resp_cookies[@remember_cookie]
    assert Repo.get!(Session, session.id).expires_at == session.expires_at

    logged_out = delete(restart.(), ~p"/logout")
    assert logged_out.resp_cookies[@remember_cookie].max_age == 0
    assert json_response(get(restart.(), ~p"/session"), 401)
  end

  test "expired, revoked, and invalid remember cookies cannot restore access" do
    %{user: user} = bootstrap_owner_fixture()

    for reason <- [:expired, :revoked, :invalid] do
      conn = post(build_conn(), ~p"/login", %{"user" => %{"email" => user.email, "password" => valid_user_password(), "remember_device" => "true"}})
      session = Repo.get!(Session, Accounts.session_id_for_token(get_session(conn, :user_token)))
      cookie = conn.resp_cookies[@remember_cookie].value

      value =
        case reason do
          :expired ->
            session |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -1)) |> Repo.update!()
            cookie

          :revoked ->
            {:ok, _} = Accounts.revoke_user_session(user, session.id, nil)
            cookie

          :invalid ->
            "invalid"
        end

      denied = build_conn() |> put_req_cookie(@remember_cookie, value) |> get(~p"/session")
      assert json_response(denied, 401)
      assert denied.resp_cookies[@remember_cookie].max_age == 0
      refute get_session(denied, :user_token)
    end
  end

  test "browser login records the forwarded IP and bounded peer provenance when the peer is a trusted proxy",
       %{conn: conn} do
    setup_trusted_proxies(["10.42.0.0/16"])
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    conn =
      conn
      |> Map.put(:remote_ip, {10, 42, 0, 50})
      |> put_req_header("x-forwarded-for", "203.0.113.55, 10.42.0.50")
      |> post(~p"/login", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    session = Repo.get!(Session, Accounts.session_id_for_token(get_session(conn, :user_token)))
    audit = Repo.get_by!(AuditEvent, action: "auth.login", actor_user_id: user.id)

    assert session.ip_address == "203.0.113.55"
    assert audit.ip_address == "203.0.113.55"

    assert audit.details["ingress_peer_provenance"] == %{
             "client_ip_source" => "x_forwarded_for",
             "immediate_peer_ip" => "10.42.0.50",
             "inspected_hops" => 2
           }
  end

  test "browser login omits peer provenance when forwarding comes from an untrusted peer", %{
    conn: conn
  } do
    setup_trusted_proxies(["10.42.0.0/16"])
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    conn =
      conn
      |> Map.put(:remote_ip, {198, 51, 100, 20})
      |> put_req_header("x-forwarded-for", "203.0.113.55")
      |> post(~p"/login", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    session = Repo.get!(Session, Accounts.session_id_for_token(get_session(conn, :user_token)))
    audit = Repo.get_by!(AuditEvent, action: "auth.login", actor_user_id: user.id)

    assert session.ip_address == "198.51.100.20"
    assert audit.ip_address == "198.51.100.20"
    refute Map.has_key?(audit.details, "ingress_peer_provenance")
  end

  test "browser login falls back to the peer when trusted forwarding input is malformed", %{
    conn: conn
  } do
    setup_trusted_proxies(["10.42.0.0/16"])
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    conn =
      conn
      |> Map.put(:remote_ip, {10, 42, 0, 50})
      |> put_req_header("x-forwarded-for", <<255>>)
      |> post(~p"/login", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    session = Repo.get!(Session, Accounts.session_id_for_token(get_session(conn, :user_token)))
    audit = Repo.get_by!(AuditEvent, action: "auth.login", actor_user_id: user.id)

    assert session.ip_address == "10.42.0.50"
    assert audit.ip_address == "10.42.0.50"
    refute Map.has_key?(audit.details, "ingress_peer_provenance")
  end

  test "authenticated root redirects to pools", %{conn: conn} do
    bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    conn =
      post(conn, ~p"/login", %{
        "user" => %{"email" => "owner@example.com", "password" => valid_user_password()}
      })

    conn = get(conn, ~p"/")

    assert redirected_to(conn) == ~p"/admin/pools"
  end

  test "two pending login sessions cannot reuse one TOTP code" do
    %{user: user} = bootstrap_owner_fixture()
    {:ok, setup} = Accounts.enable_totp_for_user(user)

    pending =
      for _ <- 1..2 do
        build_conn() |> post(~p"/login", %{"user" => %{"email" => user.email, "password" => valid_user_password()}})
      end

    code = Accounts.current_totp_code(setup.secret)
    [first, second] = Enum.map(pending, fn conn -> post(recycle(conn), ~p"/login", %{"user" => %{"totp_code" => code}}) end)
    assert redirected_to(first) == ~p"/admin/pools"
    assert get_session(first, :user_token) != nil
    second_session_issued? = get_session(second, :user_token) != nil
    refute second_session_issued?
    assert redirected_to(second) == ~p"/login?mfa=1"
  end

  test "TOTP-required login continues on a second-factor screen", %{conn: conn} do
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
    {:ok, %{secret: secret}} = Accounts.enable_totp_for_user(user)

    pending_mfa =
      post(conn, ~p"/login", %{
        "user" => %{"email" => user.email, "password" => valid_user_password(), "remember_device" => "true"}
      })

    assert redirected_to(pending_mfa) == ~p"/login?mfa=1"
    assert get_session(pending_mfa, :pending_mfa_user_id) == user.id
    assert get_session(pending_mfa, :pending_mfa_email) == user.email
    refute get_session(pending_mfa, :user_token)
    refute pending_mfa.resp_cookies[@remember_cookie]

    mfa_page = pending_mfa |> recycle() |> get(~p"/login?mfa=1")
    html = html_response(mfa_page, 200)

    assert extracted_page_title(html) == "Second factor - Codex Pooler"
    assert html =~ ~s(id="login-mfa-form")
    assert html =~ ~s(id="login-totp-panel")
    assert html =~ ~s(id="user_totp_code_otp")
    assert html =~ ~s(phx-hook="OtpInput")
    assert html =~ ~s(name="user[totp_code]")
    assert html =~ ~s(data-otp-value)
    assert html =~ ~s(id="user_totp_code_digit_0")
    assert html =~ ~s(id="user_totp_code_digit_5")
    assert html =~ ~s(data-otp-slot="0")
    assert html =~ ~s(data-otp-slot="5")
    assert html =~ ~s(autocomplete="one-time-code")
    assert html =~ ~s(inputmode="numeric")
    assert html =~ ~s(maxlength="6")

    document = LazyHTML.from_document(html)

    assert document
           |> LazyHTML.query("#user_totp_code_digit_0[autofocus]")
           |> Enum.count() == 1

    assert document
           |> LazyHTML.query("[data-otp-slot][autofocus]")
           |> Enum.count() == 1

    assert document |> LazyHTML.query("#user_totp_code[autofocus]") |> Enum.empty?()

    refute html =~ ~s(name="user[email]")
    refute html =~ ~s(name="user[password]")
    refute html =~ ~s(name="user[recovery_code]")

    failed = post(recycle(pending_mfa), ~p"/login", %{"user" => %{"totp_code" => "invalid"}})
    refute failed.resp_cookies[@remember_cookie]
    refute get_session(failed, :user_token)

    conn =
      post(recycle(failed), ~p"/login", %{
        "user" => %{"totp_code" => Accounts.current_totp_code(secret)}
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    assert get_session(conn, :user_token)
    refute get_session(conn, :pending_mfa_user_id)
    refute get_session(conn, :pending_mfa_email)
    refute get_session(conn, :pending_mfa_remember_device)
    assert conn.resp_cookies[@remember_cookie].max_age > 0
  end

  test "TOTP-required login can finish with an unused recovery code", %{conn: conn} do
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
    {:ok, %{recovery_codes: [recovery_code | _]}} = Accounts.enable_totp_for_user(user)

    missing_totp =
      post(conn, ~p"/login", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    assert redirected_to(missing_totp) == ~p"/login?mfa=1"

    recovery_page = missing_totp |> recycle() |> get(~p"/login?mfa=1&method=recovery")
    recovery_html = html_response(recovery_page, 200)

    assert recovery_html =~ ~s(id="login-recovery-panel")
    assert recovery_html =~ ~s(name="user[recovery_code]")
    assert LazyHTML.from_document(recovery_html) |> LazyHTML.query("[autofocus]") |> Enum.empty?()
    refute recovery_html =~ ~s(name="user[totp_code]")

    conn =
      post(recycle(missing_totp), ~p"/login", %{
        "user" => %{
          "recovery_code" => recovery_code,
          "remember_device" => "true"
        }
      })

    assert redirected_to(conn) == ~p"/admin/pools"
    assert get_session(conn, :user_token)

    refute conn.resp_cookies[@remember_cookie]

    reused =
      post(build_conn() |> init_test_session(%{pending_mfa_user_id: user.id, pending_mfa_password_version: Accounts.password_credential_version(Accounts.get_user!(user.id))}), ~p"/login", %{
        "user" => %{"recovery_code" => recovery_code}
      })

    assert redirected_to(reused) == ~p"/login?mfa=1&method=recovery"
  end

  test "a refused recovery code returns to the recovery code field", %{conn: conn} do
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
    {:ok, _setup} = Accounts.enable_totp_for_user(user)

    pending = post(conn, ~p"/login", %{"user" => %{"email" => user.email, "password" => valid_user_password()}})
    recovery_page = pending |> recycle() |> get(~p"/login?mfa=1&method=recovery")
    refused = post(recycle(recovery_page), ~p"/login", %{"user" => %{"recovery_code" => "mistyped-code"}})

    html = refused |> recycle() |> get(redirected_to(refused)) |> html_response(200)

    assert html =~ "Recovery code is invalid."
    assert html =~ ~s(name="user[recovery_code]")
    refute html =~ ~s(name="user[totp_code]")

    refused_totp = post(recycle(refused), ~p"/login", %{"user" => %{"totp_code" => "000000"}})
    html = refused_totp |> recycle() |> get(redirected_to(refused_totp)) |> html_response(200)

    assert html =~ "Authenticator code is invalid."
    assert html =~ ~s(name="user[totp_code]")
  end

  test "a pending second-factor session without a password version cannot complete the login" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
    %{user: operator, temporary_password: temporary_password} = operator_fixture(owner)
    {:ok, %{recovery_codes: [recovery_code | _]}} = Accounts.enable_totp_for_user(operator)

    for session <- [%{pending_mfa_user_id: operator.id}, %{pending_mfa_user_id: operator.id, pending_mfa_password_version: ""}] do
      unbound = post(build_conn() |> init_test_session(session), ~p"/login", %{"user" => %{"recovery_code" => recovery_code}})
      refute get_session(unbound, :user_token)
      refute get_session(unbound, :pending_mfa_user_id)
      assert redirected_to(unbound) =~ "/login"
    end

    # Control: the same recovery code still completes a login that verified the password first.
    pending = post(build_conn(), ~p"/login", %{"user" => %{"email" => operator.email, "password" => temporary_password}})
    assert get_session(pending, :pending_mfa_password_version) == Accounts.password_credential_version(Accounts.get_user!(operator.id))
    completed = post(recycle(pending), ~p"/login", %{"user" => %{"recovery_code" => recovery_code}})
    assert get_session(completed, :user_token)
    refute get_session(completed, :pending_mfa_password_version)
  end

  test "a pending second-factor login ends when the operator's password is reset", %{conn: conn} do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
    %{user: operator, temporary_password: temporary_password} = operator_fixture(owner)
    {:ok, %{recovery_codes: [recovery_code | _]}} = Accounts.enable_totp_for_user(operator)

    pending = post(conn, ~p"/login", %{"user" => %{"email" => operator.email, "password" => temporary_password}})
    assert redirected_to(pending) == ~p"/login?mfa=1"
    assert get_session(pending, :pending_mfa_user_id) == operator.id

    assert {:ok, _result} =
             Accounts.reset_operator_password(owner, operator, %{"new_password" => "manual-reset-pass-123", "password_change_required" => false}, %{request_id: "pending-mfa-reset"})

    stale = post(recycle(pending), ~p"/login", %{"user" => %{"recovery_code" => recovery_code}})
    refute get_session(stale, :user_token)
    refute get_session(stale, :pending_mfa_user_id)
    assert redirected_to(stale) =~ "/login"

    # The recovery code was not consumed by the rejected continuation.
    fresh = post(build_conn(), ~p"/login", %{"user" => %{"email" => operator.email, "password" => "manual-reset-pass-123"}})
    assert redirected_to(fresh) == ~p"/login?mfa=1"
    completed = post(recycle(fresh), ~p"/login", %{"user" => %{"recovery_code" => recovery_code}})
    assert get_session(completed, :user_token)
  end

  test "password change API requires current password, preserves the current session, revokes parallel sessions, and accepts the new password",
       %{
         conn: conn
       } do
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    assert {:ok, %{token: parallel_token}} =
             Accounts.login_user(%{"email" => user.email, "password" => valid_user_password()})

    conn =
      post(conn, ~p"/login", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    current_token = get_session(conn, :user_token)
    assert Accounts.get_user_by_session_token(current_token)
    assert Accounts.get_user_by_session_token(parallel_token)

    Phoenix.PubSub.subscribe(
      CodexPooler.PubSub,
      CodexPoolerWeb.UserAuth.user_sessions_topic(user.id)
    )

    conn =
      post(conn, ~p"/settings/password", %{
        "user" => %{
          "current_password" => valid_user_password(),
          "new_password" => "new-bootstrap-pass-456"
        }
      })

    assert json_response(conn, 200) == %{"authenticated" => true, "status" => "ok"}
    assert get_session(conn, :user_token) == current_token
    assert Accounts.get_user_by_session_token(current_token)
    refute Accounts.get_user_by_session_token(parallel_token)

    assert_receive {:disconnect_user_sessions, %{user_id: user_id, except_live_socket_id: except_live_socket_id}}

    assert user_id == user.id

    assert except_live_socket_id ==
             CodexPoolerWeb.UserAuth.live_socket_id_for_token(current_token)

    conn = delete(conn, ~p"/logout")
    assert redirected_to(conn) == ~p"/login"

    old_password =
      post(build_conn(), ~p"/login", %{
        "user" => %{"email" => "owner@example.com", "password" => valid_user_password()}
      })

    assert redirected_to(old_password) == ~p"/login"

    new_password =
      post(build_conn(), ~p"/login", %{
        "user" => %{"email" => "owner@example.com", "password" => "new-bootstrap-pass-456"}
      })

    assert redirected_to(new_password) == ~p"/admin/pools"
    assert get_session(new_password, :user_token)
  end

  test "login preserves only browser-safe local return_to paths", %{conn: conn} do
    bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    internal_conn =
      conn
      |> init_test_session(%{})
      |> put_session(:user_return_to, "/admin/pools")

    conn =
      post(internal_conn, ~p"/login", %{
        "user" => %{"email" => "owner@example.com", "password" => valid_user_password()}
      })

    assert redirected_to(conn) == ~p"/admin/pools"

    for unsafe_return_to <- [
          "https://example.com/evil",
          "/%09evil.example",
          "/\tevil.example",
          "/\nevil.example",
          "/\revil.example",
          "/\\evil.example"
        ] do
      conn =
        build_conn()
        |> init_test_session(%{})
        |> put_session(:user_return_to, unsafe_return_to)
        |> post(~p"/login", %{
          "user" => %{"email" => "owner@example.com", "password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/admin/pools"
    end
  end

  test "password change API rejects anonymous and invalid password requests", %{conn: conn} do
    %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})

    anonymous =
      post(conn, ~p"/settings/password", %{
        "user" => %{"new_password" => "new-bootstrap-pass-456"}
      })

    assert redirected_to(anonymous) == ~p"/login"

    conn =
      post(build_conn(), ~p"/login", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    current_token = get_session(conn, :user_token)

    missing_current_password =
      post(conn, ~p"/settings/password", %{
        "user" => %{"new_password" => "new-bootstrap-pass-456"}
      })

    assert %{"error" => %{"code" => "invalid_current_password"}} =
             json_response(missing_current_password, 422)

    assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    assert Accounts.get_user_by_session_token(current_token)
    refute Accounts.get_user_by_email_and_password(user.email, "new-bootstrap-pass-456")

    wrong_current_password =
      post(conn, ~p"/settings/password", %{
        "user" => %{
          "current_password" => "wrong-current-password",
          "new_password" => "new-bootstrap-pass-456"
        }
      })

    assert %{"error" => %{"code" => "invalid_current_password"}} =
             json_response(wrong_current_password, 422)

    assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    assert Accounts.get_user_by_session_token(current_token)
    refute Accounts.get_user_by_email_and_password(user.email, "new-bootstrap-pass-456")

    invalid =
      post(conn, ~p"/settings/password", %{
        "user" => %{"current_password" => valid_user_password(), "new_password" => "short"}
      })

    assert %{"error" => %{"code" => "invalid_password"}} = json_response(invalid, 422)
    assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
  end

  describe "forced password change auth flow" do
    @tag :forced_password_change
    test "normal login redirects active operators to pools when the flag is false", %{
      conn: conn
    } do
      %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: false})

      conn =
        post(conn, ~p"/login", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/admin/pools"
      assert token = get_session(conn, :user_token)
      assert Accounts.get_user_by_session_token(token)
    end

    @tag :forced_password_change
    test "login redirects operators who must change their password", %{conn: conn} do
      %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: true})

      conn =
        post(conn, ~p"/login", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/password/change-required"
      assert token = get_session(conn, :user_token)
      assert Accounts.get_user_by_session_token(token)
    end

    @tag :forced_password_change
    test "logout stays available while a password change is required", %{conn: conn} do
      %{user: user, token: token} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: true})

      conn = log_in_user(conn, user, token)
      conn = delete(conn, ~p"/logout")

      assert redirected_to(conn) == ~p"/login"
      refute Accounts.get_user_by_session_token(get_session(conn, :user_token))
    end

    @tag :forced_password_change
    test "forced password changes require confirmation before mutating the password", %{
      conn: conn
    } do
      %{user: user, token: token} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: true})

      conn = log_in_user(conn, user, token)
      {:ok, view, _html} = live(conn, ~p"/password/change-required")

      assert has_element?(view, "#password-change-logo span.uppercase", "CODEX POOLER")
      refute has_element?(view, "#password-change-logo img")

      assert has_element?(view, "#password-change-required-form")
      assert has_element?(view, "#password-change-form")
      assert has_element?(view, "h1.uppercase.text-primary", "Choose a private password")
      assert has_element?(view, "#auth-footer", "Codex Pooler")

      assert has_element?(
               view,
               "#auth-footer a[href='https://www.codex-pooler.com/']",
               "Codex Pooler"
             )

      for params <- [
            %{"new_password" => "new-bootstrap-pass-456"},
            %{"new_password" => "new-bootstrap-pass-456", "new_password_confirmation" => ""},
            %{
              "new_password" => "new-bootstrap-pass-456",
              "new_password_confirmation" => "different-pass-456"
            }
          ] do
        html =
          view
          |> element("#password-change-form")
          |> render_submit(%{"user" => params})

        assert html =~ "Passwords do not match."
        assert Repo.reload!(user).password_change_required
        assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
        refute Accounts.get_user_by_email_and_password(user.email, "new-bootstrap-pass-456")
      end
    end

    test "Chinese locale translates forced password change and length errors", %{conn: conn} do
      %{user: user, token: token} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: true})

      conn = conn |> log_in_user(user, token) |> put_locale("zh-CN")
      {:ok, view, _html} = live(conn, ~p"/password/change-required")

      assert has_element?(view, "h1", "设置专用密码")
      assert has_element?(view, "#password-change-form", "确认新密码")

      view
      |> element("#password-change-form")
      |> render_submit(%{"user" => %{"new_password" => "short", "new_password_confirmation" => "short"}})

      assert has_element?(view, "#flash-error", "长度应至少为 8 个字符")
    end

    @tag :forced_password_change
    test "forced password changes submit the change-required form, clear the flag, revoke parallel sessions, and land on pools",
         %{conn: conn} do
      %{user: user, token: token} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: true})

      assert {:ok, %{token: parallel_token}} =
               Accounts.login_user(%{"email" => user.email, "password" => valid_user_password()})

      conn = log_in_user(conn, user, token)

      Phoenix.PubSub.subscribe(
        CodexPooler.PubSub,
        CodexPoolerWeb.UserAuth.user_sessions_topic(user.id)
      )

      {:ok, view, _html} = live(conn, ~p"/password/change-required")

      assert has_element?(view, "#password-change-required-form")
      assert has_element?(view, "#password-change-form")

      view
      |> element("#password-change-form")
      |> render_submit(%{
        "user" => %{
          "new_password" => "new-bootstrap-pass-456",
          "new_password_confirmation" => "new-bootstrap-pass-456"
        }
      })

      assert_redirect(view, ~p"/admin/pools")

      assert_receive {:disconnect_user_sessions, %{user_id: user_id, except_live_socket_id: except_live_socket_id}}

      assert user_id == user.id
      assert except_live_socket_id == CodexPoolerWeb.UserAuth.live_socket_id_for_token(token)

      reloaded_user = Repo.get!(User, user.id)
      refute reloaded_user.password_change_required

      assert token = get_session(conn, :user_token)
      assert Accounts.get_user_by_session_token(token)
      refute Accounts.get_user_by_session_token(parallel_token)
    end

    @tag :forced_password_change
    test "password-change-required users can still reach the change-required page", %{conn: conn} do
      %{user: user, token: token} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: true})

      conn = log_in_user(conn, user, token)

      assert {:ok, _view, _html} = live(conn, ~p"/password/change-required")
    end

    @tag :forced_password_change
    test "password-change-required users cannot access /admin/operators and are redirected to change-required",
         %{conn: conn} do
      %{user: user, token: token} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      user = update_user(user, %{password_change_required: true})

      conn = log_in_user(conn, user, token)

      assert {:error, {:redirect, %{to: "/password/change-required"}}} =
               live(conn, ~p"/admin/operators")
    end
  end

  describe "inactive operator auth" do
    @tag :inactive_operator_login
    test "inactive users cannot log in", %{conn: _conn} do
      %{user: user} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})

      inactive_user = update_user(user, %{status: "disabled"})

      conn =
        post(build_conn(), ~p"/login", %{
          "user" => %{"email" => inactive_user.email, "password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/login"
      refute get_session(conn, :user_token)
    end
  end

  defp update_user(%User{} = user, attrs) do
    user
    |> Ecto.Changeset.change(attrs)
    |> Repo.update!()
  end

  defp setup_trusted_proxies(trusted_proxies) do
    settings = %OperationalSettings{trusted_proxies: trusted_proxies}
    previous = CodexPooler.TestAppEnv.restore_on_exit(OperationalSettings)

    Application.put_env(
      :codex_pooler,
      OperationalSettings,
      previous
      |> Keyword.put(:settings, settings)
      |> Keyword.put(:use_instance_settings?, false)
    )
  end

  defp extracted_page_title(html) do
    [_, title] = Regex.run(~r/<title[^>]*>(.*?)<\/title>/s, html)

    title
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end
end
