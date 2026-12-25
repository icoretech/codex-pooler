defmodule CodexPooler.Accounts.TOTPSetup do
  @moduledoc """
  The one-time values of a two-factor setup: the authenticator secret while the setup waits
  for its first code, the recovery codes once that code was accepted.

  Pages keep it in their process only, so inspecting it, as a crash report does with the
  state of a page, renders neither.
  """

  @derive {Inspect, only: []}
  defstruct secret: nil, recovery_codes: []

  @type t :: %__MODULE__{secret: String.t() | nil, recovery_codes: [String.t()]}
end
