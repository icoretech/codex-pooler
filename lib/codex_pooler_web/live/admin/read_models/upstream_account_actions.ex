defmodule CodexPoolerWeb.Admin.UpstreamAccountActions do
  @moduledoc false

  use Gettext, backend: CodexPoolerWeb.Gettext

  @type action :: %{required(:available?) => boolean(), required(:reason) => String.t() | nil}

  @spec assignment_unavailable_reason([map()]) :: String.t() | nil
  def assignment_unavailable_reason([]), do: gettext("Assign this account to a Pool before using account actions.")
  def assignment_unavailable_reason([_assignment | _assignments]), do: nil

  @doc """
  Why the viewer cannot change an account, or `nil`: it has no Pool, or it also
  serves a Pool the viewer has no access to, which the server refuses.
  """
  @spec manage_unavailable_reason([map()], boolean()) :: String.t() | nil
  def manage_unavailable_reason([_assignment | _assignments], false),
    do: gettext("You must have access to every Pool using this upstream to manage the account.")

  def manage_unavailable_reason(assignments, _can_manage?), do: assignment_unavailable_reason(assignments)

  @spec relink_unavailable_reason(boolean()) :: String.t() | nil
  def relink_unavailable_reason(true), do: nil
  def relink_unavailable_reason(false), do: gettext("You must have access to every Pool using this upstream to relink the account.")

  @doc "An otherwise available action stays available only without a reason against it."
  @spec restrict(action(), String.t() | nil) :: action()
  def restrict(%{available?: true}, reason) when is_binary(reason), do: %{available?: false, reason: reason}
  def restrict(action, _reason), do: action
end
