defmodule CodexPoolerWeb.Admin.UsageCapPolicyForm do
  @moduledoc false

  use Gettext, backend: CodexPoolerWeb.Gettext

  import Phoenix.Component, only: [to_form: 2]

  alias Ecto.Changeset

  @types %{reserve_percent: :integer, five_hour_reserve_percent: :integer}
  @fields Map.keys(@types)
  @param_keys Enum.flat_map(@fields, &[Atom.to_string(&1), "_unused_#{&1}"])

  @type policy :: %{usage_cap_percent: 1..99 | nil, five_hour_usage_cap_percent: 1..99 | nil}
  @type action :: :validate | :submit | nil

  @spec form(policy(), term(), action()) :: Phoenix.HTML.Form.t()
  def form(policy, params \\ %{}, action \\ nil) do
    changeset =
      if is_nil(action) do
        values = %{
          reserve_percent: remaining(policy.usage_cap_percent),
          five_hour_reserve_percent: remaining(policy.five_hour_usage_cap_percent)
        }

        Changeset.change({values, @types})
      else
        changeset(params)
      end

    changeset
    |> Map.put(:action, action)
    |> form_for_changeset()
  end

  @spec form_for_changeset(Changeset.t()) :: Phoenix.HTML.Form.t()
  def form_for_changeset(%Changeset{} = changeset), do: to_form(changeset, as: :usage_cap_policy)

  @spec changeset(term()) :: Changeset.t()
  def changeset(params) when is_map(params) and not is_struct(params) do
    values = Map.take(params, Enum.map(@fields, &Atom.to_string/1))

    changeset =
      {%{}, @types}
      |> Changeset.cast(values, @fields)
      |> Changeset.validate_required(@fields)
      |> Changeset.validate_number(:reserve_percent, greater_than_or_equal_to: 0, less_than_or_equal_to: 99)
      |> Changeset.validate_number(:five_hour_reserve_percent, greater_than_or_equal_to: 0, less_than_or_equal_to: 99)

    if Enum.all?(Map.keys(params), &(&1 in @param_keys)) do
      changeset
    else
      Changeset.add_error(changeset, :reserve_percent, dgettext("errors", "contains unexpected fields"))
    end
  end

  def changeset(_params) do
    {%{}, @types}
    |> Changeset.change()
    |> Changeset.add_error(:reserve_percent, dgettext("errors", "must be a policy form"))
  end

  @spec parse(term()) :: {:ok, policy()} | {:error, Changeset.t()}
  def parse(params) do
    with {:ok, reserve} <- Changeset.apply_action(changeset(params), :submit) do
      {:ok, %{usage_cap_percent: used(reserve.reserve_percent), five_hour_usage_cap_percent: used(reserve.five_hour_reserve_percent)}}
    end
  end

  # The UI and meters show quota remaining. Persisted policy and provider
  # counters use the share consumed. Zero reserve disables only that window.
  defp remaining(nil), do: 0
  defp remaining(cap), do: 100 - cap
  defp used(0), do: nil
  defp used(reserve), do: 100 - reserve
end
