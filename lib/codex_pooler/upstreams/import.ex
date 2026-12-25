defmodule CodexPooler.Upstreams.Import do
  @moduledoc false

  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Pools
  alias CodexPooler.Pools.Pool
  alias CodexPooler.Repo

  alias CodexPooler.Upstreams.Auth.CodexAuthJson
  alias CodexPooler.Upstreams.Lifecycle.IdentityLifecycle
  alias CodexPooler.Upstreams.PreparedAccount
  alias CodexPooler.Upstreams.TokenLinking

  @type lifecycle_error :: %{required(:code) => atom(), required(:message) => String.t()}
  @type import_result ::
          {:ok, map()}
          | {:error, Ecto.Changeset.t() | lifecycle_error() | IdentityLifecycle.identity_conflict()}

  @doc """
  Imports a Codex auth.json into a Pool.

  With `replaced_identity_id` the content must select that account: credentials
  of another account, stored or new, are refused before anything is written.
  """
  @spec import_codex_auth_json(term(), term(), binary(), Ecto.UUID.t() | nil) :: import_result()
  def import_codex_auth_json(scope, pool, content, replaced_identity_id \\ nil) do
    if Repo.in_transaction?() do
      {:error, transaction_not_allowed_error()}
    else
      with {:ok, prepared} <- prepare_codex_auth_json_account(scope, pool, content),
           :ok <- require_replaced_identity(prepared, replaced_identity_id) do
        TokenLinking.link_prepared(scope, pool, prepared, auth_json_link_options())
      end
    end
  end

  # The import witness names the account the content selects, and linking validates
  # the same witness again under the identity lock.
  defp require_replaced_identity(_prepared, nil), do: :ok
  defp require_replaced_identity(%PreparedAccount{import_witness: %{persisted: %{identity_id: identity_id}}}, identity_id), do: :ok

  defp require_replaced_identity(_prepared, _identity_id),
    do: {:error, %{code: :auth_json_account_mismatch, message: "auth.json belongs to another upstream account"}}

  @spec prepare_codex_auth_json_account(term(), term(), binary()) ::
          {:ok, PreparedAccount.t()} | {:error, Ecto.Changeset.t() | lifecycle_error()}
  def prepare_codex_auth_json_account(scope, pool, content) when is_binary(content) do
    case CodexAuthJson.parse(content) do
      {:ok, attrs} ->
        prepare_trusted_auth_json_account(scope, pool, attrs)

      {:error, %{message: message}} ->
        {:error, auth_json_import_changeset(content, content: message)}
    end
  end

  def prepare_codex_auth_json_account(_scope, _pool, _content),
    do: {:error, %{code: :invalid_request, message: "trusted upstream account is invalid"}}

  @spec import_trusted_account(Scope.t(), Pool.t(), map()) :: import_result()
  def import_trusted_account(%Scope{} = scope, %Pool{} = pool, attrs) when is_map(attrs) do
    if Repo.in_transaction?() do
      {:error, transaction_not_allowed_error()}
    else
      with {:ok, prepared} <- prepare_trusted_account(scope, pool, attrs) do
        TokenLinking.link_prepared(
          scope,
          pool,
          prepared,
          trusted_account_link_options(prepared.attrs)
        )
      end
    end
  end

  def import_trusted_account(_scope, _pool, _attrs) do
    {:error, %{code: :invalid_request, message: "trusted upstream account is invalid"}}
  end

  @spec validate_trusted_account(Scope.t(), Pool.t(), map()) ::
          {:ok, map()} | {:error, Ecto.Changeset.t() | lifecycle_error()}
  def validate_trusted_account(%Scope{} = scope, %Pool{} = pool, attrs) when is_map(attrs) do
    attrs = normalize_import_attrs(attrs)

    case import_validation_errors(attrs,
           require_refresh_token?: true,
           require_credential_provenance?: true
         ) do
      [] ->
        with :ok <- require_import_pool_operate(scope, pool), do: {:ok, attrs}

      errors ->
        {:error, import_identity_changeset(attrs, errors)}
    end
  end

  def validate_trusted_account(_scope, _pool, _attrs) do
    {:error, %{code: :invalid_request, message: "trusted upstream account is invalid"}}
  end

  @spec prepare_trusted_account(Scope.t(), Pool.t(), map()) ::
          {:ok, PreparedAccount.t()} | {:error, Ecto.Changeset.t() | lifecycle_error()}
  def prepare_trusted_account(%Scope{} = scope, %Pool{} = pool, attrs) when is_map(attrs) do
    with {:ok, attrs} <- validate_trusted_account(scope, pool, attrs) do
      prepare_import_account(scope, pool, attrs, trusted_account_link_options(attrs))
    end
  end

  def prepare_trusted_account(_scope, _pool, _attrs),
    do: {:error, %{code: :invalid_request, message: "trusted upstream account is invalid"}}

  @spec prepare_bundle_account(Scope.t(), Pool.t(), map()) ::
          {:ok, PreparedAccount.t()} | {:error, Ecto.Changeset.t() | lifecycle_error()}
  def prepare_bundle_account(%Scope{} = scope, %Pool{} = pool, attrs) when is_map(attrs) do
    with {:ok, attrs} <- validate_trusted_account(scope, pool, attrs) do
      prepare_import_bundle_account(scope, pool, attrs, trusted_account_link_options(attrs))
    end
  end

  def prepare_bundle_account(_scope, _pool, _attrs),
    do: {:error, %{code: :invalid_request, message: "trusted upstream account is invalid"}}

  @spec prepare_access_only_bundle_account(Scope.t(), Pool.t(), map()) ::
          {:ok, PreparedAccount.t()} | {:error, Ecto.Changeset.t() | lifecycle_error()}
  @doc """
  Prepares a bundle account as a copy that holds only its access token.

  A copy that refreshes rotates the refresh token it shares with the account's
  original home and revokes it there, so any refresh token in `attrs` is dropped
  before normalization. Without one, an expired access token cannot be recovered,
  so the prepared account rejects expiry instead of taking the bundle recovery
  policy.
  """
  def prepare_access_only_bundle_account(%Scope{} = scope, %Pool{} = pool, attrs) when is_map(attrs) do
    attrs = attrs |> Map.drop([:refresh_token, "refresh_token"]) |> normalize_import_attrs()

    case import_validation_errors(attrs, require_credential_provenance?: true) do
      [] ->
        with :ok <- require_import_pool_operate(scope, pool) do
          prepare_import_account(scope, pool, attrs, trusted_account_link_options(attrs))
        end

      errors ->
        {:error, import_identity_changeset(attrs, errors)}
    end
  end

  def prepare_access_only_bundle_account(_scope, _pool, _attrs),
    do: {:error, %{code: :invalid_request, message: "trusted upstream account is invalid"}}

  @spec import_trusted_account_in_transaction(Scope.t(), Pool.t(), map()) :: import_result()
  @doc """
  Imports one trusted account inside the caller's transaction.

  Callers composing multiple prepared imports must prepare the complete set first and submit it
  once through `TokenLinking.link_prepared_batch_in_transaction/3` so the union lock and preflight
  boundary is acquired exactly once.
  """
  def import_trusted_account_in_transaction(%Scope{} = scope, %Pool{} = pool, attrs)
      when is_map(attrs) do
    with {:ok, prepared} <- prepare_trusted_account(scope, pool, attrs) do
      TokenLinking.link_prepared_in_transaction(
        scope,
        pool,
        prepared,
        trusted_account_link_options(prepared.attrs)
      )
    end
  end

  def import_trusted_account_in_transaction(_scope, _pool, _attrs) do
    {:error, %{code: :invalid_request, message: "trusted upstream account is invalid"}}
  end

  defp trusted_account_link_options(attrs) do
    [
      onboarding_method: "import",
      credential_provenance: trusted_credential_provenance(attrs.credential_provenance),
      audit_action: "upstream_account.import",
      broadcast_reason: "upstream_account_bundle_imported",
      token_refresh_trigger_kind: "upstream_account_bundle_import"
    ]
  end

  defp trusted_credential_provenance(value) when value in ["codex_chatgpt_oauth", :codex_chatgpt],
    do: :codex_chatgpt

  defp trusted_credential_provenance(:unclassified), do: :unclassified
  defp trusted_credential_provenance(nil), do: :unclassified

  defp prepare_trusted_auth_json_account(scope, %Pool{} = pool, attrs) when is_map(attrs) do
    attrs = normalize_import_attrs(attrs)

    case import_validation_errors(attrs) do
      [] ->
        with :ok <- require_import_pool_operate(scope, pool) do
          prepare_import_account(scope, pool, attrs, auth_json_link_options())
        end

      errors ->
        {:error, import_identity_changeset(attrs, errors)}
    end
  end

  defp prepare_trusted_auth_json_account(_scope, _pool, attrs) when is_map(attrs) do
    attrs = normalize_import_attrs(attrs)
    {:error, import_identity_changeset(attrs, pool_id: "must select an active Pool")}
  end

  defp prepare_import_account(scope, pool, attrs, opts) do
    PreparedAccount.prepare_import(scope, pool, attrs, opts)
  end

  defp prepare_import_bundle_account(scope, pool, attrs, opts) do
    PreparedAccount.prepare_import_bundle(scope, pool, attrs, opts)
  end

  defp require_import_pool_operate(%Scope{} = scope, %Pool{} = pool) do
    case Pools.require_capability(scope, Pools.capability(:pool_operate), pool_id: pool.id) do
      {:ok, _decision} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp auth_json_link_options do
    [
      onboarding_method: "import",
      credential_provenance: :codex_chatgpt,
      audit_action: "upstream_account.import",
      broadcast_reason: "upstream_account_imported",
      quota_trigger_kind: "account_link",
      token_refresh_trigger_kind: "auth_json_import"
    ]
  end

  defp transaction_not_allowed_error do
    %{
      code: :transaction_not_allowed,
      message: "auto-publishing token linking is not allowed inside a caller-owned transaction"
    }
  end

  defp normalize_import_attrs(attrs) do
    chatgpt_account_id =
      attrs
      |> import_value(:chatgpt_account_id)
      |> Kernel.||(import_value(attrs, :account_identifier))
      |> present_string()

    account_email = attrs |> import_value(:account_email) |> normalize_email()

    %{
      chatgpt_account_id: chatgpt_account_id,
      account_identifier: chatgpt_account_id || account_email,
      account_email: account_email,
      chatgpt_user_id: attrs |> import_value(:chatgpt_user_id) |> present_string(),
      account_label: attrs |> import_value(:account_label) |> present_string(),
      workspace_id: attrs |> import_value(:workspace_id) |> present_string(),
      workspace_label: attrs |> import_value(:workspace_label) |> present_string(),
      seat_type: attrs |> import_value(:seat_type) |> present_string(),
      pool_id: attrs |> import_value(:pool_id) |> present_string(),
      plan_label: attrs |> import_value(:plan_label) |> present_string(),
      token:
        attrs
        |> import_value(:token)
        |> Kernel.||(import_value(attrs, :access_token))
        |> present_string(),
      refresh_token: attrs |> import_value(:refresh_token) |> present_string(),
      access_token_expires_at:
        attrs
        |> import_value(:access_token_expires_at)
        |> parse_optional_datetime(),
      credential_provenance: import_value(attrs, :credential_provenance),
      credential_provenance_present?:
        Map.has_key?(attrs, :credential_provenance) or
          Map.has_key?(attrs, "credential_provenance"),
      import_metadata:
        attrs
        |> import_value(:import_metadata)
        |> normalize_import_metadata()
    }
  end

  defp import_value(attrs, key) when is_map(attrs) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end

  defp import_validation_errors(attrs, opts \\ []) do
    []
    |> maybe_add_error(blank?(attrs.account_identifier), :account_identifier, "is required")
    |> maybe_add_error(blank?(attrs.account_label), :account_label, "is required")
    |> maybe_add_error(blank?(attrs.token), :token, "is required")
    |> maybe_add_error(
      Keyword.get(opts, :require_refresh_token?, false) and blank?(attrs.refresh_token),
      :refresh_token,
      "is required"
    )
    |> maybe_add_error(
      Keyword.get(opts, :require_credential_provenance?, false) and
        not attrs.credential_provenance_present?,
      :credential_provenance,
      "is invalid"
    )
    |> maybe_add_error(
      Keyword.get(opts, :require_credential_provenance?, false) and
        attrs.credential_provenance_present? and
        attrs.credential_provenance not in [nil, "codex_chatgpt_oauth"],
      :credential_provenance,
      "is invalid"
    )
  end

  defp import_identity_changeset(attrs, errors) do
    data = %{
      account_identifier: attrs[:account_identifier],
      account_label: attrs[:account_label],
      plan_label: attrs[:plan_label],
      pool_id: attrs[:pool_id],
      credential_provenance: attrs[:credential_provenance],
      token: ""
    }

    {%{},
     %{
       account_identifier: :string,
       account_label: :string,
       plan_label: :string,
       pool_id: :string,
       credential_provenance: :string,
       token: :string
     }}
    |> Ecto.Changeset.cast(data, Map.keys(data))
    |> Map.put(:action, :insert)
    |> then(fn changeset ->
      Enum.reduce(errors, changeset, fn {field, message}, changeset ->
        Ecto.Changeset.add_error(changeset, field, message)
      end)
    end)
  end

  defp auth_json_import_changeset(_content, errors) do
    data = %{content: "", pool_id: nil}

    {%{}, %{content: :string, pool_id: :string}}
    |> Ecto.Changeset.cast(data, [:content, :pool_id])
    |> Map.put(:action, :insert)
    |> then(fn changeset ->
      Enum.reduce(errors, changeset, fn {field, message}, changeset ->
        Ecto.Changeset.add_error(changeset, field, message)
      end)
    end)
  end

  defp normalize_import_metadata(%{} = metadata) do
    metadata
    |> Enum.reduce(%{}, fn
      {key, value}, acc when is_binary(key) and is_binary(value) -> Map.put(acc, key, value)
      {key, value}, acc when is_binary(key) and is_boolean(value) -> Map.put(acc, key, value)
      {key, value}, acc when is_binary(key) and is_integer(value) -> Map.put(acc, key, value)
      {_key, _value}, acc -> acc
    end)
  end

  defp normalize_import_metadata(_metadata), do: %{}

  defp maybe_add_error(errors, true, field, message), do: [{field, message} | errors]
  defp maybe_add_error(errors, false, _field, _message), do: errors

  defp parse_optional_datetime(%DateTime{} = value), do: DateTime.truncate(value, :microsecond)
  defp parse_optional_datetime(nil), do: nil

  defp parse_optional_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> DateTime.truncate(datetime, :microsecond)
      _invalid -> nil
    end
  end

  defp parse_optional_datetime(_value), do: nil

  defp present_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp present_string(_value), do: nil

  defp normalize_email(value) do
    value
    |> present_string()
    |> case do
      nil -> nil
      email -> String.downcase(email)
    end
  end

  defp blank?(value), do: is_nil(value) or value == ""
end
