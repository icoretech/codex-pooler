defmodule CodexPoolerWeb.UpstreamRelinkLink do
  @moduledoc false

  use CodexPoolerWeb, :verified_routes

  alias CodexPooler.InstanceSettings

  @spec path(Ecto.UUID.t()) :: String.t()
  def path(identity_id), do: ~p"/admin/upstreams/#{identity_id}?action=relink"

  @spec url(Ecto.UUID.t()) :: String.t() | nil
  def url(identity_id) do
    case URI.new(InstanceSettings.current().operator.login_base_url) do
      {:ok, %URI{scheme: scheme, host: host} = base} when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        route = URI.parse(path(identity_id))
        public_path = String.trim_trailing(base.path || "", "/") <> route.path
        URI.to_string(%{base | userinfo: nil, path: public_path, query: route.query, fragment: nil})

      _unusable_base ->
        nil
    end
  end
end
