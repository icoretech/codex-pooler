defmodule CodexPoolerWeb.RememberDevice do
  @moduledoc false

  import Plug.Conn

  @cookie "_codex_pooler_remember_device"
  @options [http_only: true, same_site: "Lax", path: "/"]

  @spec put(Plug.Conn.t(), binary(), DateTime.t() | nil) :: Plug.Conn.t()
  def put(conn, token, %DateTime{} = expires_at) do
    max_age = DateTime.diff(expires_at, DateTime.utc_now(), :second)

    if max_age > 0 do
      put_resp_cookie(conn, @cookie, token, [encrypt: true, max_age: max_age] ++ @options)
    else
      forget(conn)
    end
  end

  def put(conn, _token, nil), do: forget(conn)

  @spec fetch(Plug.Conn.t()) :: binary() | nil
  def fetch(conn) do
    conn = fetch_cookies(conn, encrypted: [@cookie])
    get_cookies(conn)[@cookie]
  end

  @spec forget(Plug.Conn.t()) :: Plug.Conn.t()
  def forget(conn) do
    if Map.has_key?(conn.req_cookies, @cookie), do: delete_resp_cookie(conn, @cookie, @options), else: conn
  end
end
