defmodule CodexPooler.Accounts.MFA do
  @moduledoc false

  import Bitwise
  import Ecto.Changeset
  import Ecto.Query

  alias CodexPooler.Accounts.{AuditLog, OperatorEvents, RecoveryCode, Session, TOTPSetting, TOTPSetup, User}
  alias CodexPooler.Repo

  @recovery_code_bytes 10
  @recovery_code_count 10
  @totp_secret_bytes 20
  @totp_period_seconds 30
  @totp_digits 6

  @invalid_totp_key_message "CODEX_POOLER_TOTP_ENCRYPTION_KEY must be 32 raw bytes or base64-encoded 32 bytes"

  @spec validate_totp_encryption_key!(term()) :: :ok
  def validate_totp_encryption_key!(value) when is_binary(value) and byte_size(value) == 32, do: :ok

  def validate_totp_encryption_key!(value) when is_binary(value) do
    case Base.decode64(value) do
      {:ok, decoded} when byte_size(decoded) == 32 -> :ok
      _invalid -> raise @invalid_totp_key_message
    end
  end

  def validate_totp_encryption_key!(_value), do: raise(@invalid_totp_key_message)

  @doc "Starts a two-factor setup. Nothing is stored until `confirm_totp_setup/4` accepts a code."
  @spec new_totp_setup() :: TOTPSetup.t()
  def new_totp_setup, do: %TOTPSetup{secret: generate_totp_secret()}

  @doc """
  Turns on the second factor once a code proves that the operator's authenticator holds the secret.

  The accepted code counts as used, so it cannot sign in. The result carries the recovery codes.

  With `:session_token` the browser session must still be active. A password reset revokes the
  sessions under the same user lock, so a page it signed out cannot add a factor afterwards.
  """
  @spec confirm_totp_setup(User.t(), TOTPSetup.t(), term()) :: {:ok, TOTPSetup.t()} | {:error, confirm_error()}
  @spec confirm_totp_setup(User.t(), TOTPSetup.t(), term(), [verification_option() | {:session_token, term()}]) ::
          {:ok, TOTPSetup.t()} | {:error, confirm_error()}
  def confirm_totp_setup(%User{} = user, %TOTPSetup{secret: secret} = setup, code, opts \\ []) when is_binary(secret) do
    Repo.transaction(fn ->
      # The user exists before its first setting, so this also serializes initial enrollment.
      locked_user = Repo.one(from u in User, where: u.id == ^user.id, lock: "FOR UPDATE")
      unless match?(%User{status: "active", deleted_at: nil}, locked_user), do: Repo.rollback(:invalid_credentials)
      unless current_session?(user, opts), do: Repo.rollback(:invalid_session)

      existing = Repo.get_by(TOTPSetting, user_id: user.id)
      if existing && existing.status == "active", do: Repo.rollback(:totp_already_enabled)

      confirmed_at = Keyword.get(opts, :clock, &DateTime.utc_now/0).()
      step = matching_totp_step(secret, code, confirmed_at) || Repo.rollback(:invalid_totp_code)
      %TOTPSetup{setup | secret: nil, recovery_codes: activate_totp!(user, existing, secret, step)}
    end)
    |> broadcast_operator_mfa_change(user)
  end

  defp current_session?(user, opts) do
    case Keyword.fetch(opts, :session_token) do
      {:ok, token} when is_binary(token) ->
        token_hash = :crypto.hash(:sha256, token)

        Repo.exists?(
          from s in Session,
            where: s.user_id == ^user.id and s.session_token_hash == ^token_hash,
            where: s.status == "active" and s.expires_at > ^DateTime.utc_now()
        )

      {:ok, _no_token} ->
        false

      :error ->
        true
    end
  end

  defp activate_totp!(user, existing, secret, step) do
    encrypted_secret = encrypt_totp_secret!(secret)
    now = DateTime.utc_now()
    recovery_generation = if existing, do: existing.recovery_generation + 1, else: 1

    setting_changes = %{
      secret_ciphertext: encrypted_secret,
      secret_key_version: totp_key_version(),
      recovery_generation: recovery_generation,
      last_used_step: step,
      status: "active",
      enrolled_at: now,
      verified_at: now,
      disabled_at: nil,
      updated_at: now
    }

    setting =
      if existing do
        existing
        |> change(setting_changes)
        |> Repo.update!()
      else
        %TOTPSetting{user_id: user.id, created_at: now}
        |> change(setting_changes)
        |> Repo.insert!()
      end

    revoke_recovery_codes(setting.id, now)
    codes = insert_recovery_codes(user, setting, now)

    AuditLog.record_user_event(user, %{
      action: "auth.totp_enrolled",
      target_type: "totp_setting",
      target_id: setting.id
    })

    codes
  end

  defp broadcast_operator_mfa_change({:ok, _result} = result, %User{id: user_id}) do
    _ = OperatorEvents.broadcast_update("operator.totp_update", %{operator_id: user_id})
    result
  end

  defp broadcast_operator_mfa_change(result, _user), do: result

  @spec totp_enabled?(User.t() | term()) :: boolean()
  def totp_enabled?(%User{id: user_id}) do
    Repo.exists?(
      from setting in TOTPSetting,
        where: setting.user_id == ^user_id and setting.status == "active"
    )
  end

  def totp_enabled?(_user), do: false

  @spec current_totp_code(binary()) :: String.t()
  def current_totp_code(secret) when is_binary(secret) do
    totp_code(secret, DateTime.utc_now())
  end

  @doc """
  Turns the second factor off and revokes the unused recovery codes.

  The caller holds the lock on the user row and has decided who may ask.
  """
  @spec disable_totp_in_transaction(User.t(), DateTime.t()) :: :ok | {:error, :totp_not_enabled}
  def disable_totp_in_transaction(%User{id: user_id}, now) do
    case Repo.get_by(TOTPSetting, user_id: user_id, status: "active") do
      nil ->
        {:error, :totp_not_enabled}

      setting ->
        setting |> change(status: "disabled", disabled_at: now, updated_at: now) |> Repo.update!()
        revoke_recovery_codes(setting.id, now)
        :ok
    end
  end

  # Internal trusted clock, sampled after locking; browser/facade callers cannot supply it.
  @type verification_option :: {:clock, (-> DateTime.t())}
  @type confirm_error :: :invalid_totp_code | :totp_already_enabled | :invalid_credentials | :invalid_session

  @spec verify_second_factor(User.t(), term(), term(), map()) :: :ok | {:error, atom()}
  @spec verify_second_factor(User.t(), term(), term(), map(), [verification_option()]) :: :ok | {:error, atom()}
  def verify_second_factor(%User{} = user, totp_code, recovery_code, metadata, opts \\ []) do
    Repo.transaction(fn ->
      user = Repo.one(from u in User, where: u.id == ^user.id, lock: "FOR UPDATE")

      unless match?(%User{status: "active", deleted_at: nil}, user), do: Repo.rollback(:invalid_credentials)

      setting = Repo.get_by(TOTPSetting, user_id: user.id, status: "active")

      case verify_setting(user, setting, totp_code, recovery_code, metadata, opts) do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp verify_setting(_user, nil, _totp_code, _recovery_code, _metadata, _opts), do: :ok

  defp verify_setting(user, setting, totp_code, recovery_code, metadata, opts) do
    cond do
      normalize_totp_code(totp_code) != "" -> consume_totp_code(setting, totp_code, opts)
      normalize_recovery_code(recovery_code) != "" -> consume_recovery_code(user, setting, recovery_code, metadata)
      true -> {:error, :totp_required}
    end
  end

  defp consume_totp_code(setting, code, opts) do
    secret = decrypt_totp_secret!(setting.secret_ciphertext)
    now = Keyword.get(opts, :clock, &DateTime.utc_now/0).()

    case matching_totp_step(secret, code, now) do
      step when is_integer(step) and (is_nil(setting.last_used_step) or step > setting.last_used_step) ->
        setting |> change(last_used_step: step, verified_at: now, updated_at: now) |> Repo.update!()
        :ok

      _ ->
        {:error, :invalid_totp_code}
    end
  end

  defp consume_recovery_code(user, setting, recovery_code, metadata) do
    now = DateTime.utc_now()
    code_hash = hash_recovery_code(recovery_code)

    {count, rows} =
      Repo.update_all(
        from(c in RecoveryCode,
          where:
            c.user_id == ^user.id and c.totp_setting_id == ^setting.id and c.status == "active" and
              c.code_hash == ^code_hash,
          select: c.id
        ),
        set: [status: "used", used_at: now]
      )

    case {count, rows} do
      {1, [code_id]} ->
        AuditLog.record_user_event(user, %{
          action: "auth.recovery_code_used",
          target_type: "recovery_code",
          target_id: code_id,
          metadata: metadata
        })

        :ok

      _ ->
        {:error, :invalid_recovery_code}
    end
  end

  defp revoke_recovery_codes(setting_id, now) do
    Repo.update_all(
      from(c in RecoveryCode, where: c.totp_setting_id == ^setting_id and c.status == "active"),
      set: [status: "revoked", used_at: now]
    )
  end

  defp insert_recovery_codes(user, setting, now) do
    codes = Enum.map(1..@recovery_code_count, fn _ -> generate_recovery_code() end)

    rows =
      Enum.map(codes, fn code ->
        %{
          id: Ecto.UUID.generate(),
          user_id: user.id,
          totp_setting_id: setting.id,
          code_hash: hash_recovery_code(code),
          status: "active",
          created_at: now
        }
      end)

    Repo.insert_all(RecoveryCode, rows)
    codes
  end

  defp hash_recovery_code(code), do: :crypto.hash(:sha256, normalize_recovery_code(code))

  defp normalize_totp_code(code) when is_binary(code), do: String.replace(code, ~r/\D/, "")
  defp normalize_totp_code(_code), do: ""

  defp normalize_recovery_code(code) do
    code
    |> to_string()
    |> String.trim()
    |> String.upcase()
    |> String.replace("-", "")
  end

  defp totp_key_version do
    config = Application.get_env(:codex_pooler, CodexPooler.Accounts, [])
    Keyword.get(config, :totp_key_version, "v1")
  end

  defp totp_encryption_key do
    config = Application.get_env(:codex_pooler, CodexPooler.Accounts, [])
    configured = Keyword.get(config, :totp_encryption_key)

    cond do
      is_binary(configured) and byte_size(configured) == 32 ->
        configured

      is_binary(configured) ->
        :ok = validate_totp_encryption_key!(configured)
        Base.decode64!(configured)

      local_totp_key_fallback?() ->
        :crypto.hash(:sha256, "codex-pooler-local-totp-key")

      true ->
        raise @invalid_totp_key_message
    end
  end

  defp local_totp_key_fallback? do
    Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() in [:dev, :test]
  end

  defp encrypt_totp_secret!(secret) do
    nonce = :crypto.strong_rand_bytes(12)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        totp_encryption_key(),
        nonce,
        secret,
        "totp",
        true
      )

    nonce <> tag <> ciphertext
  end

  defp decrypt_totp_secret!(<<nonce::binary-size(12), tag::binary-size(16), ciphertext::binary>>) do
    :crypto.crypto_one_time_aead(
      :aes_256_gcm,
      totp_encryption_key(),
      nonce,
      ciphertext,
      "totp",
      tag,
      false
    )
  end

  defp generate_totp_secret do
    @totp_secret_bytes
    |> :crypto.strong_rand_bytes()
    |> Base.encode32(case: :upper, padding: false)
  end

  defp generate_recovery_code do
    raw =
      Base.encode32(:crypto.strong_rand_bytes(@recovery_code_bytes), case: :upper, padding: false)

    <<left::binary-size(4), mid::binary-size(4), right::binary-size(4), _rest::binary>> = raw
    Enum.join([left, mid, right], "-")
  end

  defp matching_totp_step(secret, code, now) do
    normalized = normalize_totp_code(code)

    # Pick the newest matching step before checking consumption, including rare code collisions.
    Enum.find_value([1, 0, -1], fn offset ->
      at = DateTime.add(now, offset * @totp_period_seconds, :second)
      if Plug.Crypto.secure_compare(totp_code(secret, at), normalized), do: div(DateTime.to_unix(at), @totp_period_seconds)
    end)
  end

  defp totp_code(secret, %DateTime{} = at) do
    key = Base.decode32!(secret, case: :mixed, padding: false)
    counter = div(DateTime.to_unix(at), @totp_period_seconds)
    counter_binary = <<counter::unsigned-big-integer-size(64)>>
    hmac = :crypto.mac(:hmac, :sha, key, counter_binary)
    offset = :binary.last(hmac) &&& 0x0F
    part = binary_part(hmac, offset, 4)
    <<value::unsigned-big-integer-size(32)>> = part
    truncated = Bitwise.band(value, 0x7FFFFFFF)

    truncated
    |> rem(round(:math.pow(10, @totp_digits)))
    |> Integer.to_string()
    |> String.pad_leading(@totp_digits, "0")
  end
end
