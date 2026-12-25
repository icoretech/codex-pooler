defmodule CodexPooler.Accounts.OperatorTOTPTest do
  use CodexPooler.DataCase, async: false

  import CodexPooler.AccountsFixtures

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.{MFA, RecoveryCode, Scope, Session, SessionNotifier, TOTPSetting}
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.Repo

  setup do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
    %{user: operator, temporary_password: password} = operator_fixture(owner, %{"password_change_required" => "false"})
    %{owner: owner, scope: Scope.for_user(owner), operator: operator, password: password, totp: totp_fixture(operator)}
  end

  test "an owner turns off another operator's TOTP", %{owner: owner, scope: scope, operator: operator, password: password, totp: totp} do
    [used_code, unused_code | _] = totp.recovery_codes
    credentials = %{"email" => operator.email, "password" => password}
    assert {:ok, %{session: session}} = Accounts.login_user(Map.put(credentials, "recovery_code", used_code))
    Phoenix.PubSub.subscribe(CodexPooler.PubSub, SessionNotifier.user_sessions_topic(operator.id))

    assert {:ok, disabled} = Accounts.disable_operator_totp(scope, operator.id, operator_metadata())

    assert disabled.id == operator.id
    refute Accounts.totp_enabled?(operator)
    assert %{status: "disabled", disabled_at: %DateTime{}, recovery_generation: 1} = Repo.reload!(totp.setting)
    assert recovery_code_statuses(operator) == %{"revoked" => 9, "used" => 1}

    assert Repo.reload!(session).status == "revoked"
    assert_receive {:disconnect_user_sessions, %{user_id: user_id, except_live_socket_id: nil}}
    assert user_id == operator.id
    assert {:ok, _login} = Accounts.login_user(credentials)

    assert audit = Repo.get_by(AuditEvent, action: "operator.totp_disable", actor_user_id: owner.id)
    assert audit.target_type == "user"
    assert audit.target_id == operator.id
    assert audit.details == %{"email" => operator.email}
    refute inspect(audit) =~ totp.secret
    refute inspect(audit) =~ unused_code
  end

  test "the operator can set TOTP up again with the next recovery generation", %{scope: scope, operator: operator, totp: totp} do
    assert {:ok, _operator} = Accounts.disable_operator_totp(scope, operator)
    again = totp_fixture(operator)

    assert again.setting.id == totp.setting.id
    assert again.setting.recovery_generation == 2
    assert again.setting.disabled_at == nil
    assert MFA.verify_second_factor(operator, nil, hd(totp.recovery_codes), %{}) == {:error, :invalid_recovery_code}
    assert MFA.verify_second_factor(operator, Accounts.current_totp_code(totp.secret), nil, %{}) == {:error, :invalid_totp_code}
    assert :ok = MFA.verify_second_factor(operator, nil, hd(again.recovery_codes), %{})
    assert :ok = MFA.verify_second_factor(operator, Accounts.current_totp_code(again.secret), nil, %{})
  end

  test "a disabled account can lose its TOTP and stays disabled", %{scope: scope, operator: operator} do
    assert {:ok, _operator} = Accounts.deactivate_operator(scope, operator, %{})
    assert {:ok, %{status: "disabled"}} = Accounts.disable_operator_totp(scope, operator)
    refute Accounts.totp_enabled?(operator)
  end

  test "refuses anyone but an owner, one's own account, and an account without TOTP", %{owner: owner, scope: scope, operator: operator} do
    %{user: admin} = operator_fixture(owner)
    totp_fixture(owner)
    totp_fixture(admin)

    assert Accounts.disable_operator_totp(operator, admin) == {:error, :operator_management_denied}
    assert Accounts.disable_operator_totp(scope, owner) == {:error, :self_operator_password_change}
    assert Accounts.disable_operator_totp(scope, Ecto.UUID.generate()) == {:error, :invalid_operator}
    assert Accounts.totp_enabled?(owner)
    assert Accounts.totp_enabled?(admin)

    assert {:ok, _operator} = Accounts.disable_operator_totp(scope, admin)
    assert {:ok, _login} = Accounts.complete_second_factor_login(admin.id, %{})
    assert Accounts.disable_operator_totp(scope, admin) == {:error, :totp_not_enabled}
    assert Repo.aggregate(from(s in Session, where: s.user_id == ^admin.id and s.status == "active"), :count) == 1
    assert Repo.aggregate(from(e in AuditEvent, where: e.action == "operator.totp_disable"), :count) == 1
  end

  test "leaves a deleted account alone", %{scope: scope, operator: operator} do
    operator |> change(deleted_at: DateTime.utc_now()) |> Repo.update!()

    assert Accounts.disable_operator_totp(scope, operator.id) == {:error, :invalid_operator}
    assert Accounts.disable_operator_totp(scope, operator) == {:error, :invalid_operator}
    assert Repo.get_by!(TOTPSetting, user_id: operator.id).status == "active"
  end

  defp recovery_code_statuses(operator) do
    Repo.all(from code in RecoveryCode, where: code.user_id == ^operator.id, group_by: code.status, select: {code.status, count()})
    |> Map.new()
  end
end
