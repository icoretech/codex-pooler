defmodule CodexPoolerWeb.Admin.OperatorsLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Swoosh.TestAssertions
  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures, only: [pool_fixture: 1]

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.{Session, User}
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.Pools
  alias CodexPooler.Pools.OperatorPoolAssignment
  alias CodexPooler.Repo
  alias CodexPoolerWeb.Admin.AvatarComponents
  alias Swoosh.Adapters.Local.Storage

  defmodule RefusingMailAdapter do
    use Swoosh.Adapter

    @impl true
    def deliver(_email, _config), do: {:error, :refused}
  end

  setup :register_and_log_in_user

  @tag :create_generated_operator
  test "creates a generated-password operator and renders required selectors", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    assert has_element?(view, "#admin-operators-live")
    assert has_element?(view, "#operators-page-header")
    assert has_element?(view, "#operator-page-create-action")
    refute has_element?(view, "#operator-create-form")

    open_create_dialog(view)

    assert has_element?(view, "#operator-create-dialog[open]")
    assert has_element?(view, "#operator-create-form")
    assert has_element?(view, "#operator_email")
    assert has_element?(view, "#operator_display_name")
    assert has_element?(view, "#operator_password_mode")
    assert has_element?(view, "#operator_password")
    assert has_element?(view, "#operator_password_change_required")
    assert has_element?(view, "#operator_send_email")
    assert has_element?(view, "#operator_role")
    assert has_element?(view, "#operator_pool_ids_group")
    assert has_element?(view, "#operator-create-cancel + #operator-create-submit")
    assert_admin_dialog_docs_link(view, "operator-create-dialog-footer")
    assert has_element?(view, "#operators-cards")
    refute has_element?(view, "#operators-table-scroll-region")
    assert has_element?(view, "#operator-row-#{user.id}[data-role='operator-card']")
    assert has_element?(view, "#operator-row-#{user.id}-role", "Instance owner")

    assert has_element?(
             view,
             "#operator-row-#{user.id}-pools-panel-trigger[aria-expanded='false']" <>
               "[aria-controls='operator-row-#{user.id}-pools-panel']"
           )

    assert has_element?(view, "#operator-row-#{user.id}-pools-count", "All Pools")
    assert has_element?(view, "#operator-actions-menu-#{user.id}")
    assert has_element?(view, "#operator-row-#{user.id}-totp", "Not set up")
    assert has_element?(view, "#operator-row-#{user.id}-totp [aria-label='TOTP not set up']")
    assert has_element?(view, "#operator-row-#{user.id}-joined-at")

    assert has_element?(
             view,
             "#operator-row-#{user.id}-password-policy",
             "No password change required"
           )

    refute has_element?(view, "#operator-row-#{user.id}-password-policy", "current")
    assert has_element?(view, "#operator-row-#{user.id}-last-login-at")
    refute has_element?(view, "#operator-row-#{user.id}-last-login-label")

    assert has_element?(
             view,
             "#operator-row-#{user.id}-avatar img[src='#{AvatarComponents.gravatar_url(user.email, size: 80)}']"
           )

    assert has_element?(view, "#reset-operator-password-#{user.id}[disabled]")
    refute has_element?(view, "#resend-operator-email-#{user.id}")

    html =
      view
      |> element("#operator-create-form")
      |> render_submit(%{
        "operator" => %{
          "email" => "generated.operator@example.com",
          "display_name" => "Generated Operator",
          "password_mode" => "generated",
          "password" => "",
          "password_change_required" => "true",
          "send_email" => "true"
        }
      })

    temporary_password = extract_temporary_password!(html)
    operator = Accounts.get_user_by_email("generated.operator@example.com")

    assert %User{} = operator
    assert operator.password_change_required
    refute operator.password_hash == temporary_password

    assert Accounts.get_user_by_email_and_password(operator.email, temporary_password).id ==
             operator.id

    assert has_element?(
             view,
             "#operator-create-temporary-password-receipt",
             "must use it on next sign in"
           )

    assert has_element?(view, "#operator-create-dialog[open]")
    assert has_element?(view, "#operator-create-temporary-password-value", temporary_password)
    assert has_element?(view, "#operator-create-copy-temporary-password")
    assert_admin_dialog_docs_link(view, "operator-create-temporary-password-receipt-footer")
    assert has_element?(view, "#operator-row-#{operator.id}", "Generated Operator")
    assert has_element?(view, "#operator-row-#{operator.id}-last-login-at", "not yet")
    assert_email_sent(to: {"", operator.email}, subject: "Codex Pooler operator access")
  end

  test "renders active TOTP shield state for enrolled operators", %{conn: conn, user: user} do
    %{setting: setting} = totp_fixture(user)

    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    assert setting.status == "active"
    assert has_element?(view, "#operator-row-#{user.id}-totp", "Enabled")
    assert has_element?(view, "#operator-row-#{user.id}-totp [aria-label='TOTP enabled']")
  end

  test "filters operators with the pool-style search and status controls", %{
    conn: conn,
    scope: scope
  } do
    %{user: active_operator} =
      operator_fixture(scope, %{
        "email" => "alpha.filter@example.com",
        "display_name" => "Alpha Filter"
      })

    %{user: disabled_operator} =
      operator_fixture(scope, %{
        "email" => "beta.filter@example.com",
        "display_name" => "Beta Filter"
      })

    assert {:ok, _disabled} = Accounts.deactivate_operator(scope, disabled_operator, %{})

    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    assert has_element?(view, "#operator-filter-form")
    assert has_element?(view, "#operator_filters_query[placeholder='Search operators...']")
    assert has_element?(view, "#operator-filter-query-clear")
    assert has_element?(view, "#operator-status-filter [data-role='status-filter-trigger']")
    assert has_element?(view, "#operator-status-filter [data-status='disabled']", "Disabled")
    refute has_element?(view, "#operator-status-filter [data-status='locked']")

    view
    |> element("#operator-filter-form")
    |> render_change(%{
      "operator_filters" => %{"query" => "alpha", "status" => "all"}
    })

    assert has_element?(view, "#operator-row-#{active_operator.id}", "Alpha Filter")
    refute has_element?(view, "#operator-row-#{disabled_operator.id}", "Beta Filter")

    view |> element("#operator-filter-query-clear") |> render_click()
    assert has_element?(view, "#operator-row-#{disabled_operator.id}", "Beta Filter")

    view |> element("#operator-status-filter [data-status='disabled']") |> render_click()

    assert has_element?(view, "#operator-row-#{disabled_operator.id}", "Disabled")
    refute has_element?(view, "#operator-row-#{active_operator.id}", "Alpha Filter")
  end

  test "defers pool option reloads while an operator dialog is open", %{
    conn: conn,
    scope: scope
  } do
    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    open_create_dialog(view)
    assert has_element?(view, "#operator_pool_ids_group")

    {:ok, late_pool} =
      Pools.create_pool(scope, %{slug: "late-operator-pool", name: "Late Operator Pool"})

    assert {:ok, _result} =
             Accounts.create_operator(
               scope,
               %{
                 "email" => "concurrent.operator@example.com",
                 "display_name" => "Concurrent Operator",
                 "password" => "ConcurrentPass123!",
                 "send_email" => "false"
               },
               %{}
             )

    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#operator-create-dialog[open]")
    refute has_element?(view, "#operator_pool_id_#{late_pool.id}_option")

    view |> element("#operator-create-cancel") |> render_click()
    refute has_element?(view, "#operator-create-dialog[open]")

    open_create_dialog(view)
    assert has_element?(view, "#operator_pool_id_#{late_pool.id}_option")
  end

  test "live-updates when operators change elsewhere", %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    refute render(view) =~ "Live Updated Operator"

    assert {:ok, %{user: operator}} =
             Accounts.create_operator(
               scope,
               %{
                 "email" => "live.updated.operator@example.com",
                 "display_name" => "Live Updated Operator",
                 "password" => "LiveUpdatedPass123!",
                 "send_email" => "false"
               },
               %{}
             )

    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#operator-row-#{operator.id}", "Live Updated Operator")
  end

  test "creates an instance admin with selected Pool assignments", %{conn: conn} do
    pool = pool_fixture(%{slug: "live-operator-pool", name: "Live Operator Pool"})
    {:ok, view, _html} = live(conn, ~p"/admin/operators")
    open_create_dialog(view)

    assert has_element?(view, "#operator_pool_id_#{pool.id}_option", "Live Operator Pool")

    view
    |> element("#operator-create-form")
    |> render_submit(%{
      "operator" => %{
        "email" => "assigned.live.operator@example.com",
        "display_name" => "Assigned Live Operator",
        "password_mode" => "manual",
        "password" => "ManualTempPass123!",
        "password_change_required" => "true",
        "send_email" => "false",
        "role" => "instance_admin",
        "pool_ids" => [pool.id]
      }
    })

    operator = Accounts.get_user_by_email("assigned.live.operator@example.com")

    assert %User{} = operator

    assert Repo.get_by(OperatorPoolAssignment,
             user_id: operator.id,
             pool_id: pool.id,
             status: "active"
           )

    assert Accounts.operator_lifecycle(operator) == %{
             role: "instance_admin",
             assigned_pool_ids: [pool.id]
           }

    assert has_element?(view, "#operator-row-#{operator.id}", "Assigned Live Operator")
    assert has_element?(view, "#operator-row-#{operator.id}-role", "Instance admin")
    assert has_element?(view, "#operator-row-#{operator.id}-pools-count", "1 Pool")
  end

  test "toggles the assigned-Pools panel from the footer cell", %{conn: conn} do
    pool = pool_fixture(%{slug: "panel-operator-pool", name: "Panel Operator Pool"})
    {:ok, view, _html} = live(conn, ~p"/admin/operators")
    open_create_dialog(view)

    view
    |> element("#operator-create-form")
    |> render_submit(%{
      "operator" => %{
        "email" => "panel.operator@example.com",
        "display_name" => "Panel Operator",
        "password_mode" => "manual",
        "password" => "ManualTempPass123!",
        "password_change_required" => "true",
        "send_email" => "false",
        "role" => "instance_admin",
        "pool_ids" => [pool.id]
      }
    })

    operator = Accounts.get_user_by_email("panel.operator@example.com")
    panel = "#operator-row-#{operator.id}-pools-panel"
    trigger = "#operator-row-#{operator.id}-pools-panel-trigger"

    assert has_element?(view, "#{panel}[aria-hidden='true'][inert]")
    assert has_element?(view, "#{trigger}[aria-expanded='false']")

    view |> element(trigger) |> render_click()

    assert has_element?(view, "#{panel}[aria-hidden='false']")
    refute has_element?(view, "#{panel}[inert]")
    assert has_element?(view, "#{trigger}[aria-expanded='true']")
    assert has_element?(view, panel, "Panel Operator Pool")

    view |> element(trigger) |> render_click()

    assert has_element?(view, "#{panel}[aria-hidden='true'][inert]")
    assert has_element?(view, "#{trigger}[aria-expanded='false']")
  end

  test "creates a manual-password operator and sends the text credential email", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/operators")
    open_create_dialog(view)

    view
    |> element("#operator-create-form")
    |> render_submit(%{
      "operator" => %{
        "email" => "manual.operator@example.com",
        "display_name" => "Manual Operator",
        "password_mode" => "manual",
        "password" => "ManualTempPass123!",
        "password_change_required" => "true",
        "send_email" => "true"
      }
    })

    operator = Accounts.get_user_by_email("manual.operator@example.com")

    assert %User{} = operator
    assert operator.password_change_required

    assert Accounts.get_user_by_email_and_password(operator.email, "ManualTempPass123!").id ==
             operator.id

    assert has_element?(view, "#operator-create-dialog[open]")
    assert has_element?(view, "#operator-create-temporary-password-value", "ManualTempPass123!")
    # A click beside the dialog, or Escape, must not discard a password that is shown only once.
    refute has_element?(view, "#operator-create-dialog .modal-backdrop button")

    assert_email_sent(fn email ->
      assert email.to == [{"", operator.email}]
      assert email.subject == "Codex Pooler operator access"
      assert email.text_body =~ "Temporary password: ManualTempPass123!"
      assert length(String.split(email.text_body, "ManualTempPass123!")) == 2
      refute email.html_body
      true
    end)
  end

  test "a create corrected after a rejected email still uses the manual password", %{conn: conn, scope: scope} do
    operator_fixture(scope, %{"email" => "taken@example.com"})
    {:ok, view, _html} = live(conn, ~p"/admin/operators")
    open_create_dialog(view)

    rejected = view |> form("#operator-create-form", operator: %{email: "taken@example.com", password_mode: "manual", password: "ManualTempPass123!", send_email: "false"}) |> render_submit()
    refute rejected =~ "ManualTempPass123!"
    view |> form("#operator-create-form", operator: %{email: "corrected@example.com", password: "ManualTempPass123!"}) |> render_submit()

    assert %User{} = Accounts.get_user_by_email_and_password("corrected@example.com", "ManualTempPass123!")
  end

  test "creates an operator with current password when password change is unchecked", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/admin/operators")
    open_create_dialog(view)

    view
    |> element("#operator-create-form")
    |> render_submit(%{
      "operator" => %{
        "email" => "current-password.operator@example.com",
        "display_name" => "Current Password Operator",
        "password_mode" => "manual",
        "password" => "ManualTempPass123!",
        "password_change_required" => "false",
        "send_email" => "false"
      }
    })

    operator = Accounts.get_user_by_email("current-password.operator@example.com")

    assert %User{} = operator
    refute operator.password_change_required

    assert has_element?(
             view,
             "#operator-row-#{operator.id}-password-policy",
             "No password change required"
           )

    refute has_element?(view, "#operator-row-#{operator.id}-password-policy", "current")
  end

  test "denies operator management UI for non-owner operators", %{scope: scope, user: owner} do
    %{user: admin, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => "admin-only@example.com",
        "password_change_required" => "false"
      })

    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => admin.email, "password" => temporary_password})

    admin_conn = log_in_user(build_conn(), admin, token)
    {:ok, view, html} = live(admin_conn, ~p"/admin/operators")

    assert html =~ "Only instance owners can manage operators."
    refute has_element?(view, "#operator-page-create-action")
    refute has_element?(view, "#operators-table")
    refute has_element?(view, "#operator-row-#{owner.id}")
  end

  test "forged instance-admin operator events deny without operator side effects", %{
    scope: scope,
    user: owner
  } do
    %{user: admin, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => "forged-admin@example.com",
        "role" => "instance_admin",
        "password_change_required" => "false"
      })

    %{user: target_operator} =
      operator_fixture(scope, %{
        "email" => "forged-target@example.com",
        "display_name" => "Forged Target",
        "role" => "instance_admin"
      })

    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => admin.email, "password" => temporary_password})

    admin_conn = log_in_user(build_conn(), admin, token)
    {:ok, view, _html} = live(admin_conn, ~p"/admin/operators")

    assert render_click(view, "open_create_operator") =~
             "Only instance owners can manage operators."

    assert render_click(view, "edit_operator", %{"id" => target_operator.id}) =~
             "Operator was not found"

    assert render_click(view, "deactivate_operator", %{"id" => target_operator.id}) =~
             "Only instance owners can manage operators."

    assert render_click(view, "reset_operator_password", %{"id" => target_operator.id}) =~
             "Operator was not found"

    assert render_submit(view, "create_operator", %{
             "operator" => %{
               "email" => "forged-created@example.com",
               "display_name" => "Forged Created",
               "password_mode" => "manual",
               "password" => "ForgedPassword123!",
               "password_change_required" => "false",
               "send_email" => "false",
               "role" => "instance_owner",
               "pool_ids" => []
             }
           }) =~ "Only instance owners can manage operators."

    assert render_submit(view, "save_operator", %{
             "operator_edit" => %{
               "id" => target_operator.id,
               "email" => target_operator.email,
               "display_name" => "Forged Escalated",
               "password_change_required" => "false",
               "role" => "instance_owner",
               "pool_ids" => []
             }
           }) =~ "Only instance owners can manage operators."

    assert render_submit(view, "save_temporary_password", %{
             "operator_reset" => %{
               "id" => target_operator.id,
               "operation" => "reset",
               "password_mode" => "manual",
               "password" => "ForgedReset123!",
               "password_change_required" => "false"
             }
           }) =~ "Only instance owners can manage operators."

    refute Accounts.get_user_by_email("forged-created@example.com")

    assert Accounts.operator_lifecycle(admin) == %{
             role: "instance_admin",
             assigned_pool_ids: []
           }

    assert Accounts.operator_lifecycle(target_operator) == %{
             role: "instance_admin",
             assigned_pool_ids: []
           }

    target_operator = Accounts.get_user!(target_operator.id)
    assert target_operator.status == "active"
    assert target_operator.display_name == "Forged Target"
    assert owner.status == "active"
  end

  for operation <- ["reset", "reactivate"] do
    @tag :self_password_guard
    test "rejects a forged self #{operation} submit without an open dialog", %{conn: conn, user: owner} do
      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      before_rows = operator_password_rows()
      password = Accounts.generate_temporary_password()

      html = render_submit(view, "save_temporary_password", %{"operator_reset" => %{"id" => owner.id, "operation" => unquote(operation), "password_mode" => "manual", "password" => password, "password_change_required" => "false", "send_email" => "true"}})

      unchanged? = before_rows == operator_password_rows()
      assert unchanged?
      assert Process.alive?(view.pid)
      refute has_element?(view, "#operator-temporary-password-dialog-receipt")
      refute html =~ password
      refute Accounts.get_user_by_email_and_password(owner.email, password)
      assert_no_email_sent()
    end
  end

  @tag :self_password_guard
  test "rejects opening self reactivation", %{conn: conn, user: owner} do
    {:ok, view, _html} = live(conn, ~p"/admin/operators")
    assert render_click(view, "reactivate_operator", %{"id" => owner.id}) =~ "Use account settings to change your own password."
    refute has_element?(view, "#operator-password-dialog[open]")
  end

  @tag :self_password_guard
  test "password submit requires the current dialog target and operation", %{conn: conn, scope: scope, user: owner} do
    %{user: target} = operator_fixture(scope, %{"send_email" => "false"})
    %{user: other} = operator_fixture(scope, %{"send_email" => "false"})
    {:ok, view, _html} = live(conn, ~p"/admin/operators")
    before_rows = operator_password_rows()
    password = Accounts.generate_temporary_password()
    params = %{"id" => target.id, "operation" => "reset", "password_mode" => "manual", "password" => password, "password_change_required" => "false", "send_email" => "true"}

    assert render_submit(view, "save_temporary_password", %{"operator_reset" => params}) =~ "Operator was not found"
    view |> element("#reset-operator-password-#{target.id}") |> render_click()

    for altered <- [Map.put(params, "id", other.id), Map.put(params, "id", owner.id), Map.put(params, "id", "invalid"), Map.delete(params, "id"), Map.put(params, "operation", "reactivate"), Map.put(params, "operation", "invalid"), Map.delete(params, "operation")] do
      html = render_submit(view, "save_temporary_password", %{"operator_reset" => altered})
      unchanged? = before_rows == operator_password_rows()
      assert unchanged?
      refute html =~ password
      assert has_element?(view, "#operator-password-dialog[open]")
    end

    view |> element("#operator-reset-password-cancel") |> render_click()
    assert render_submit(view, "save_temporary_password", %{"operator_reset" => params}) =~ "Operator was not found"
    unchanged? = before_rows == operator_password_rows()
    assert unchanged?
    assert_no_email_sent()
  end

  for operation <- ["reset", "reactivate"] do
    @tag :self_password_guard
    test "#{operation} keeps the selected operator and manual password through validation", %{conn: conn, scope: scope} do
      %{user: target, temporary_password: original_password} = operator_fixture(scope, %{"password_change_required" => "false", "send_email" => "false"})
      {:ok, %{token: token}} = Accounts.login_user(%{"email" => target.email, "password" => original_password})
      operation = unquote(operation)
      if operation == "reactivate", do: Accounts.deactivate_operator(scope, target, %{})
      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      opener = if operation == "reset", do: "reset_operator_password", else: "reactivate_operator"
      render_click(view, opener, %{"id" => target.id})
      view |> element("#operator-reset-password-form") |> render_submit(%{"operator_reset" => %{"password_mode" => "manual", "password" => "short", "send_email" => "false"}})
      assert has_element?(view, "#flash-error", "password should be at least 8 character(s)")
      refute has_element?(view, "#flash-error", "%{count}")
      assert has_element?(view, "#operator-reset-password-form input[name='operator_reset[id]'][value='#{target.id}']")
      assert has_element?(view, "#operator-reset-password-form input[name='operator_reset[operation]'][value='#{operation}']")
      password = Accounts.generate_temporary_password()
      view |> element("#operator-reset-password-form") |> render_submit(%{"operator_reset" => %{"password_mode" => "manual", "password" => password, "password_change_required" => "false", "send_email" => "false"}})
      assert has_element?(view, "#operator-temporary-password-dialog-receipt")
      assert Accounts.get_user_by_email_and_password(target.email, password)
      refute Accounts.get_user_by_email_and_password(target.email, original_password)
      refute Accounts.get_user_by_session_token(token)
      assert Repo.reload!(target).status == "active"
      refute Repo.reload!(target).password_change_required
      assert Process.alive?(view.pid)
      assert_no_email_sent()
    end
  end

  defp operator_password_rows, do: {Repo.all(User), Repo.all(Session), Repo.all(AuditEvent)}

  test "edits operator role and selected Pool assignments", %{conn: conn, scope: scope} do
    original_pool = pool_fixture(%{slug: "live-edit-original", name: "Live Edit Original"})
    new_pool = pool_fixture(%{slug: "live-edit-new", name: "Live Edit New"})

    %{user: operator} =
      operator_fixture(scope, %{
        "email" => "role-edit.operator@example.com",
        "role" => "instance_admin",
        "pool_ids" => [original_pool.id]
      })

    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    view |> element("#edit-operator-#{operator.id}") |> render_click()

    assert has_element?(view, "#operator_edit_pool_id_#{original_pool.id}[checked]")
    assert has_element?(view, "#operator_edit_pool_id_#{new_pool.id}")

    view
    |> element("#operator-edit-form")
    |> render_submit(%{
      "operator_edit" => %{
        "id" => operator.id,
        "email" => "role-edit.operator@example.com",
        "display_name" => "Role Edited Operator",
        "password_change_required" => "true",
        "role" => "instance_owner",
        "pool_ids" => [new_pool.id]
      }
    })

    assert Accounts.operator_lifecycle(operator) == %{
             role: "instance_owner",
             assigned_pool_ids: []
           }

    refute Repo.get_by(OperatorPoolAssignment,
             user_id: operator.id,
             pool_id: original_pool.id,
             status: "active"
           )

    refute Repo.get_by(OperatorPoolAssignment,
             user_id: operator.id,
             pool_id: new_pool.id,
             status: "active"
           )

    assert has_element?(view, "#operator-row-#{operator.id}", "Role Edited Operator")
  end

  describe "an operator editor opened before another owner changed the operator" do
    test "a rename does not restore a revoked Pool assignment", %{conn: conn, scope: scope} do
      pool = pool_fixture(%{slug: "stale-edit-revoked", name: "Stale Edit Revoked"})
      %{user: operator} = operator_fixture(scope, %{"role" => "instance_admin", "pool_ids" => [pool.id], "password_change_required" => "false"})
      {:ok, stale, _html} = live(conn, ~p"/admin/operators")
      stale |> element("#edit-operator-#{operator.id}") |> render_click()
      assert has_element?(stale, "#operator_edit_pool_id_#{pool.id}[checked]")

      assert {:ok, _operator} = Accounts.update_operator(scope, operator, %{"pool_ids" => [], "password_change_required" => "true"})
      assert Accounts.operator_lifecycle(operator).assigned_pool_ids == []
      _ = :sys.get_state(stale.pid)
      assert has_element?(stale, "#operator_edit_pool_id_#{pool.id}[checked]")

      html = stale |> form("#operator-edit-form", operator_edit: %{display_name: "Renamed After Revoke"}) |> render_submit()

      assert html =~ "Operator updated"
      edited = Repo.get!(User, operator.id)
      assert edited.display_name == "Renamed After Revoke"
      assert edited.password_change_required
      assert Accounts.operator_lifecycle(operator) == %{role: "instance_admin", assigned_pool_ids: []}
      refute Repo.get_by(OperatorPoolAssignment, user_id: operator.id, pool_id: pool.id, status: "active")
    end

    test "a rename does not restore the owner role of a demoted operator", %{conn: conn, scope: scope} do
      %{user: operator} = operator_fixture(scope, %{"role" => "instance_owner"})
      {:ok, stale, _html} = live(conn, ~p"/admin/operators")
      stale |> element("#edit-operator-#{operator.id}") |> render_click()

      assert {:ok, _operator} = Accounts.update_operator(scope, operator, %{"role" => "instance_admin", "pool_ids" => []})
      _ = :sys.get_state(stale.pid)

      stale |> form("#operator-edit-form", operator_edit: %{display_name: "Renamed After Demotion"}) |> render_submit()

      assert Repo.get!(User, operator.id).display_name == "Renamed After Demotion"
      assert Accounts.operator_lifecycle(operator).role == "instance_admin"
    end

    test "a Pool list edited there applies its ticks and unticks to the current assignments", %{conn: conn, scope: scope} do
      revoked_since = pool_fixture(%{slug: "stale-delta-revoked", name: "Stale Delta Revoked"})
      removed_here = pool_fixture(%{slug: "stale-delta-removed", name: "Stale Delta Removed"})
      added_here = pool_fixture(%{slug: "stale-delta-added", name: "Stale Delta Added"})
      granted_since = pool_fixture(%{slug: "stale-delta-granted", name: "Stale Delta Granted"})
      %{user: operator} = operator_fixture(scope, %{"role" => "instance_admin", "pool_ids" => [revoked_since.id, removed_here.id]})
      {:ok, stale, _html} = live(conn, ~p"/admin/operators")
      stale |> element("#edit-operator-#{operator.id}") |> render_click()

      assert {:ok, _operator} = Accounts.update_operator(scope, operator, %{"pool_ids" => [removed_here.id, granted_since.id]})
      _ = :sys.get_state(stale.pid)
      assert has_element?(stale, "#operator_edit_pool_id_#{revoked_since.id}[checked]")

      stale |> form("#operator-edit-form", operator_edit: %{pool_ids: [revoked_since.id, added_here.id]}) |> render_submit()

      assert Enum.sort(Accounts.operator_lifecycle(operator).assigned_pool_ids) == Enum.sort([added_here.id, granted_since.id])
      refute Repo.get_by(OperatorPoolAssignment, user_id: operator.id, pool_id: revoked_since.id, status: "active")
      refute Repo.get_by(OperatorPoolAssignment, user_id: operator.id, pool_id: removed_here.id, status: "active")
    end

    test "saving the password requirement does not restore an old email or display name", %{conn: conn, scope: scope} do
      %{user: operator} = operator_fixture(scope, %{"email" => "stale-old@example.com", "display_name" => "Stale Old", "role" => "instance_admin", "password_change_required" => "true"})
      {:ok, stale, _html} = live(conn, ~p"/admin/operators")
      stale |> element("#edit-operator-#{operator.id}") |> render_click()

      assert {:ok, _operator} = Accounts.update_operator(scope, operator, %{"email" => "stale-new@example.com", "display_name" => "Stale New"})
      _ = :sys.get_state(stale.pid)

      html = stale |> form("#operator-edit-form", operator_edit: %{password_change_required: "false"}) |> render_submit()

      assert html =~ "Operator updated"
      assert %User{email: "stale-new@example.com", display_name: "Stale New", password_change_required: false} = Repo.get!(User, operator.id)
    end

    test "control: a deliberate change in that editor is still written", %{conn: conn, scope: scope} do
      kept = pool_fixture(%{slug: "stale-edit-kept", name: "Stale Edit Kept"})
      added = pool_fixture(%{slug: "stale-edit-added", name: "Stale Edit Added"})
      %{user: operator} = operator_fixture(scope, %{"role" => "instance_admin", "pool_ids" => [kept.id]})
      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      view |> element("#edit-operator-#{operator.id}") |> render_click()

      view |> form("#operator-edit-form", operator_edit: %{pool_ids: [kept.id, added.id]}) |> render_submit()
      assert Enum.sort(Accounts.operator_lifecycle(operator).assigned_pool_ids) == Enum.sort([kept.id, added.id])

      view |> element("#edit-operator-#{operator.id}") |> render_click()
      view |> form("#operator-edit-form", operator_edit: %{role: "instance_owner"}) |> render_submit()
      assert Accounts.operator_lifecycle(operator) == %{role: "instance_owner", assigned_pool_ids: []}
    end
  end

  describe "an operator edit corrected after a rejected email" do
    for role <- ["instance_admin", "instance_owner"] do
      test "keeps the role and Pools of an #{role}", %{conn: conn, scope: scope} do
        pool = pool_fixture(%{slug: "rejected-edit-kept", name: "Rejected Edit Kept"})
        operator_fixture(scope, %{"email" => "taken@example.com"})
        %{user: operator} = operator_fixture(scope, %{"role" => unquote(role), "pool_ids" => [pool.id]})
        stored = Accounts.operator_lifecycle(operator)
        {:ok, view, _html} = live(conn, ~p"/admin/operators")
        view |> element("#edit-operator-#{operator.id}") |> render_click()

        refute view |> form("#operator-edit-form", operator_edit: %{email: "taken@example.com"}) |> render_submit() =~ "Operator updated"
        assert view |> form("#operator-edit-form", operator_edit: %{email: "free@example.com"}) |> render_submit() =~ "Operator updated"

        assert Repo.get!(User, operator.id).email == "free@example.com"
        assert Accounts.operator_lifecycle(operator) == stored
      end
    end

    test "writes the other changes of the rejected submission", %{conn: conn, scope: scope} do
      removed = pool_fixture(%{slug: "rejected-edit-removed", name: "Rejected Edit Removed"})
      added = pool_fixture(%{slug: "rejected-edit-added", name: "Rejected Edit Added"})
      operator_fixture(scope, %{"email" => "taken@example.com"})
      %{user: operator} = operator_fixture(scope, %{"role" => "instance_admin", "pool_ids" => [removed.id]})
      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      view |> element("#edit-operator-#{operator.id}") |> render_click()

      view |> form("#operator-edit-form", operator_edit: %{email: "taken@example.com", display_name: "Kept Name", pool_ids: [added.id]}) |> render_submit()
      view |> form("#operator-edit-form", operator_edit: %{email: "free@example.com"}) |> render_submit()

      assert %User{email: "free@example.com", display_name: "Kept Name"} = Repo.get!(User, operator.id)
      assert Accounts.operator_lifecycle(operator) == %{role: "instance_admin", assigned_pool_ids: [added.id]}
    end

    test "keeps an unedited email and display name in the form when another field is rejected", %{conn: conn, scope: scope} do
      %{user: operator} = operator_fixture(scope, %{"email" => "unedited@example.com", "display_name" => "Unedited Name"})
      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      view |> element("#edit-operator-#{operator.id}") |> render_click()

      view |> form("#operator-edit-form", operator_edit: %{email: "not an email"}) |> render_submit()

      assert has_element?(view, "#operator_edit_email[value='not an email']")
      assert has_element?(view, "#operator_edit_display_name[value='Unedited Name']")
    end
  end

  test "edits operator email, display name, and password-change requirement", %{
    conn: conn,
    scope: scope
  } do
    %{user: operator} = operator_fixture(scope, %{"email" => "edit.operator@example.com"})
    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    view |> element("#edit-operator-#{operator.id}") |> render_click()

    assert has_element?(view, "#operator-edit-dialog[open]")
    assert has_element?(view, "#operator-edit-form")
    assert has_element?(view, "#operator_edit_email")
    assert has_element?(view, "#operator_edit_display_name")
    assert has_element?(view, "#operator_edit_password_change_required")
    assert has_element?(view, "#operator_edit_role")
    assert has_element?(view, "#operator_edit_pool_ids_group")
    assert has_element?(view, "#operator-edit-cancel + #operator-edit-submit")
    assert_admin_dialog_docs_link(view, "operator-edit-dialog-footer")

    view
    |> element("#operator-edit-form")
    |> render_submit(%{
      "operator_edit" => %{
        "email" => "edited.operator@example.com",
        "display_name" => "Edited Operator",
        "password_change_required" => "false",
        "password" => "IgnoredPass123!"
      }
    })

    edited = Repo.get!(User, operator.id)
    assert edited.email == "edited.operator@example.com"
    assert edited.display_name == "Edited Operator"
    refute edited.password_change_required
    assert has_element?(view, "#operator-row-#{operator.id}", "Edited Operator")

    assert has_element?(
             view,
             "#operator-row-#{operator.id}-password-policy",
             "No password change required"
           )
  end

  test "deactivates an operator and prevents future login", %{conn: conn, scope: scope} do
    %{user: operator, temporary_password: temporary_password} =
      operator_fixture(scope, %{"email" => "deactivate.operator@example.com"})

    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    view |> element("#deactivate-operator-#{operator.id}") |> render_click()

    assert has_element?(view, "#operator-row-#{operator.id}-status", "Disabled")

    assert has_element?(
             view,
             "#operator-row-#{operator.id} .avatar.avatar-offline"
           )

    assert Repo.get!(User, operator.id).status == "disabled"

    assert {:error, :invalid_credentials} =
             Accounts.login_user(%{"email" => operator.email, "password" => temporary_password})
  end

  @tag :last_active_admin
  test "rejects deactivating the last active operator", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    assert has_element?(view, "#deactivate-operator-#{user.id}[disabled]")
    assert has_element?(view, "#operator-row-#{user.id}-status", "Active")
    assert Repo.get!(User, user.id).status == "active"
  end

  test "resets an operator password and emails the generated temporary password", %{
    conn: conn,
    scope: scope
  } do
    %{user: operator, temporary_password: original_password} =
      operator_fixture(scope, %{"email" => "reset.operator@example.com"})

    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    view |> element("#reset-operator-password-#{operator.id}") |> render_click()

    assert has_element?(view, "#operator-password-dialog[open]")
    assert has_element?(view, "#operator-reset-password-form")
    assert has_element?(view, "#operator-reset-password-cancel + #operator-reset-password-submit")
    assert has_element?(view, "#operator-password-dialog", "reset.operator@example.com")
    assert_admin_dialog_docs_link(view, "operator-password-dialog-footer")

    html =
      view
      |> element("#operator-reset-password-form")
      |> render_submit(%{
        "operator_reset" => %{
          "password_mode" => "generated",
          "password" => "",
          "password_change_required" => "false",
          "send_email" => "true"
        }
      })

    reset_password = extract_temporary_password!(html)

    refute Accounts.get_user_by_email_and_password(operator.email, original_password)

    assert Accounts.get_user_by_email_and_password(operator.email, reset_password).id ==
             operator.id

    refute Repo.get!(User, operator.id).password_change_required

    assert has_element?(view, "#operator-temporary-password-dialog-receipt")
    assert has_element?(view, "#operator-temporary-password-dialog-value", reset_password)
    refute has_element?(view, "#operator-password-dialog .modal-backdrop button")
    assert has_element?(view, "#operator-copy-temporary-password")
    assert has_element?(view, "#operator-password-dialog-close")
    assert_admin_dialog_docs_link(view, "operator-temporary-password-dialog-receipt-footer")

    assert_email_sent(fn email ->
      assert email.to == [{"", operator.email}]
      assert email.subject == "Codex Pooler temporary password"
      assert email.text_body =~ "Temporary password: #{reset_password}"
      refute email.text_body =~ "You will be asked to change this password after sign in."
      refute email.html_body
      true
    end)
  end

  test "without email delivery a new operator still gets a password to hand over", %{conn: conn} do
    without_email_delivery!()
    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    open_create_dialog(view)
    view |> form("#operator-create-form", operator: %{email: "no-smtp@example.com"}) |> render_submit()

    assert has_element?(view, "#operator-create-temporary-password-receipt", "Operator email could not be sent. Copy the temporary password now.")
    password = view |> element("#operator-create-temporary-password-value") |> render() |> extract_temporary_password!()
    assert Accounts.get_user_by_email_and_password("no-smtp@example.com", password)
  end

  test "an empty manual password is refused instead of being generated", %{conn: conn, scope: scope} do
    %{user: operator, temporary_password: original_password} = operator_fixture(scope, %{"send_email" => "false"})
    {:ok, view, _html} = live(conn, ~p"/admin/operators")

    open_create_dialog(view)
    view |> form("#operator-create-form", operator: %{email: "blank-manual@example.com", password_mode: "manual"}) |> render_submit()

    assert has_element?(view, "#flash-error", "password can't be blank")
    refute has_element?(view, "#operator-create-temporary-password-receipt")
    refute Accounts.get_user_by_email("blank-manual@example.com")

    view |> element("#operator-create-cancel") |> render_click()
    view |> element("#reset-operator-password-#{operator.id}") |> render_click()
    view |> form("#operator-reset-password-form", operator_reset: %{password_mode: "manual"}) |> render_submit()

    assert has_element?(view, "#flash-error", "password can't be blank")
    assert has_element?(view, "#operator-reset-password-form")
    refute has_element?(view, "#operator-temporary-password-dialog-receipt")
    assert Accounts.get_user_by_email_and_password(operator.email, original_password)
  end

  for operation <- ["reset", "reactivate"] do
    test "#{operation} says that the credential email could not be sent", %{conn: conn, scope: scope} do
      %{user: operator} = operator_fixture(scope, %{"send_email" => "false"})
      operation = unquote(operation)
      if operation == "reactivate", do: Accounts.deactivate_operator(scope, operator, %{})
      CodexPooler.TestAppEnv.restore_on_exit(CodexPooler.Mailer, [])
      Application.put_env(:codex_pooler, CodexPooler.Mailer, adapter: RefusingMailAdapter)

      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      opener = if operation == "reset", do: "#reset-operator-password-#{operator.id}", else: "#reactivate-operator-#{operator.id}"
      view |> element(opener) |> render_click()
      view |> form("#operator-reset-password-form") |> render_submit()

      assert has_element?(view, "#operator-temporary-password-dialog-receipt", "Operator email could not be sent. Copy the temporary password now.")
    end
  end

  test "password reset disconnects an active target operator LiveView", %{
    conn: conn,
    scope: scope
  } do
    %{user: operator, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => "connected.operator@example.com",
        "password_change_required" => "false"
      })

    assert {:ok, %{token: operator_token}} =
             Accounts.login_user(%{"email" => operator.email, "password" => temporary_password})

    operator_conn = log_in_user(build_conn(), operator, operator_token)
    {:ok, operator_view, _html} = live(operator_conn, ~p"/admin/upstreams")

    {:ok, admin_view, _html} = live(conn, ~p"/admin/operators")

    admin_view |> element("#reset-operator-password-#{operator.id}") |> render_click()

    admin_view
    |> element("#operator-reset-password-form")
    |> render_submit(%{
      "operator_reset" => %{
        "password_mode" => "generated",
        "password" => "",
        "send_email" => "false"
      }
    })

    assert_redirect(operator_view, ~p"/login")
  end

  describe "turning off TOTP for another operator" do
    test "asks first, then lets the operator sign in with the password alone", %{conn: conn, scope: scope, user: owner} do
      name = String.duplicate("Very-long-operator-name", 4)
      %{user: operator, temporary_password: password} = operator_fixture(scope, %{"display_name" => name, "password_change_required" => "false"})
      %{user: without_totp} = operator_fixture(scope)
      %{recovery_codes: [recovery_code | _]} = totp_fixture(operator)
      totp_fixture(owner)
      credentials = %{"email" => operator.email, "password" => password}
      assert {:ok, %{token: token}} = Accounts.login_user(Map.put(credentials, "recovery_code", recovery_code))
      {:ok, operator_view, _html} = live(log_in_user(build_conn(), operator, token), ~p"/admin/pools")

      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      refute has_element?(view, "#disable-operator-totp-#{owner.id}")
      refute has_element?(view, "#disable-operator-totp-#{without_totp.id}")

      view |> element("#disable-operator-totp-#{operator.id}", "Turn off TOTP") |> render_click()
      dialog = "#operator-totp-disable-dialog[open]"
      assert has_element?(view, dialog, operator.email)
      assert has_element?(view, dialog, name)
      assert has_element?(view, dialog, "They are signed out and then sign in with the password alone until they set up TOTP again.")
      assert has_element?(view, "#operator-totp-disable-cancel + #operator-totp-disable-submit")
      assert_admin_dialog_docs_link(view, "operator-totp-disable-dialog-footer")

      view |> element("#operator-totp-disable-cancel") |> render_click()
      refute has_element?(view, "#operator-totp-disable-dialog")
      assert Accounts.totp_enabled?(operator)

      view |> element("#disable-operator-totp-#{operator.id}") |> render_click()
      view |> element("#operator-totp-disable-submit") |> render_click()
      # The second click of a double click changes nothing and reports nothing.
      render_click(view, "confirm_disable_operator_totp")

      refute has_element?(view, "#operator-totp-disable-dialog")
      assert has_element?(view, "#flash-info", "TOTP turned off")
      refute has_element?(view, "#flash-error")
      assert has_element?(view, "#operator-row-#{operator.id}-totp", "Not set up")
      refute has_element?(view, "#disable-operator-totp-#{operator.id}")
      assert_redirect(operator_view, ~p"/login")
      assert {:ok, _login} = Accounts.login_user(credentials)

      {:ok, audit_view, _html} = live(conn, ~p"/admin/audit-logs")
      event = Repo.get_by!(AuditEvent, action: "operator.totp_disable")
      sentence = audit_view |> element("#audit-log-row-#{event.id}") |> render() |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")
      assert sentence =~ "turned off TOTP for #{operator.email}"
    end

    test "says when another owner was faster", %{conn: conn, scope: scope} do
      %{user: operator} = operator_fixture(scope)
      totp_fixture(operator)
      {:ok, view, _html} = live(conn, ~p"/admin/operators")
      view |> element("#disable-operator-totp-#{operator.id}") |> render_click()
      assert {:ok, _operator} = Accounts.disable_operator_totp(scope, operator)

      view |> element("#operator-totp-disable-submit") |> render_click()

      assert has_element?(view, "#flash-error", "TOTP is already off for this operator.")
      refute has_element?(view, "#operator-totp-disable-dialog")
    end

    test "is refused for oneself, for an unknown operator and without the owner role", %{conn: conn, scope: scope, user: owner} do
      %{user: admin, temporary_password: password} = operator_fixture(scope, %{"password_change_required" => "false"})
      %{user: target} = operator_fixture(scope)
      for user <- [owner, target], do: totp_fixture(user)
      {:ok, view, _html} = live(conn, ~p"/admin/operators")

      assert render_click(view, "disable_operator_totp", %{"id" => owner.id}) =~ "Use account settings for your own account"
      assert render_click(view, "disable_operator_totp", %{"id" => admin.id}) =~ "TOTP is already off for this operator."
      assert render_click(view, "disable_operator_totp", %{"id" => "invalid"}) =~ "Operator was not found"
      refute has_element?(view, "#operator-totp-disable-dialog")

      assert {:ok, %{token: token}} = Accounts.login_user(%{"email" => admin.email, "password" => password})
      {:ok, admin_view, _html} = live(log_in_user(build_conn(), admin, token), ~p"/admin/operators")
      assert render_click(admin_view, "disable_operator_totp", %{"id" => target.id}) =~ "Operator was not found"
      render_click(admin_view, "confirm_disable_operator_totp")

      assert Accounts.totp_enabled?(owner)
      assert Accounts.totp_enabled?(target)
    end

    test "the dialog closes when the viewer stops being an owner", %{scope: scope} do
      %{user: second_owner, temporary_password: password} = operator_fixture(scope, %{"role" => "instance_owner", "password_change_required" => "false"})
      %{user: target} = operator_fixture(scope)
      totp_fixture(target)
      assert {:ok, %{token: token}} = Accounts.login_user(%{"email" => second_owner.email, "password" => password})
      {:ok, view, _html} = live(log_in_user(build_conn(), second_owner, token), ~p"/admin/operators")
      view |> element("#disable-operator-totp-#{target.id}") |> render_click()
      assert has_element?(view, "#operator-totp-disable-dialog[open]")

      assert {:ok, _operator} = Accounts.update_operator(scope, second_owner, %{"role" => "instance_admin"})

      refute has_element?(view, "#operator-totp-disable-dialog")
      render_click(view, "confirm_disable_operator_totp")
      assert Accounts.totp_enabled?(target)
    end
  end

  defp extract_temporary_password!(html) do
    case Regex.run(~r/<code[^>]*>\s*([^<\s]+)\s*<\/code>/, html) do
      [_match, temporary_password] -> temporary_password
      _match -> flunk("temporary password was not rendered in the one-time receipt")
    end
  end

  # A release without SMTP: the local mailbox adapter is configured, and its mailbox does not run.
  defp without_email_delivery! do
    CodexPooler.TestAppEnv.restore_on_exit(CodexPooler.Mailer, [])

    on_exit(fn ->
      Application.delete_env(:swoosh, :local)
      Supervisor.restart_child(Swoosh.Supervisor, Storage.Manager)
    end)

    Application.put_env(:codex_pooler, CodexPooler.Mailer, adapter: Swoosh.Adapters.Local)
    Application.put_env(:swoosh, :local, false)
    :ok = Supervisor.terminate_child(Swoosh.Supervisor, Storage.Manager)
    :ok = Storage.Memory.stop()
  end

  defp open_create_dialog(view) do
    view |> element("#operator-page-create-action") |> render_click()
  end

  defp assert_admin_dialog_docs_link(view, footer_id) do
    docs_url =
      case footer_id do
        "operator-create-dialog-footer" ->
          "https://www.codex-pooler.com/docs/operators/operators/#create-operator"

        "operator-create-temporary-password-receipt-footer" ->
          "https://www.codex-pooler.com/docs/operators/operators/#password-reset"

        "operator-edit-dialog-footer" ->
          "https://www.codex-pooler.com/docs/operators/operators/#action-menu"

        "operator-totp-disable-dialog-footer" ->
          "https://www.codex-pooler.com/docs/operators/operators/#two-factor-sign-in"

        "operator-password-dialog-footer" ->
          "https://www.codex-pooler.com/docs/operators/operators/#password-reset"

        "operator-temporary-password-dialog-receipt-footer" ->
          "https://www.codex-pooler.com/docs/operators/operators/#password-reset"
      end

    assert has_element?(
             view,
             "##{footer_id} [data-role='admin-dialog-docs-link'][href='#{docs_url}'][target='_blank'][rel='noopener noreferrer'].text-xs",
             "Docs"
           )

    assert has_element?(
             view,
             "##{footer_id}-docs-link [data-role='admin-dialog-docs-icon']"
           )
  end
end
