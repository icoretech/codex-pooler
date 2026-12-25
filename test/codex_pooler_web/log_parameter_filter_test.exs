defmodule CodexPoolerWeb.LogParameterFilterTest do
  use ExUnit.Case, async: true

  alias Phoenix.Socket.Message
  alias Plug.Conn.Query

  @secret "synthetic-value-never-logged"

  # A LiveView form arrives as one URL-encoded string, which the report of a crashed page prints.
  # The names are the ones the forms of the app submit.
  for name <- [
        "user[current_password]",
        "user[new_password]",
        "user[new_password_confirmation]",
        "operator[password]",
        "operator_reset[password]",
        "instance_settings[smtp][password]",
        "instance_settings[metrics][bearer_token]",
        "alert_channel[webhook_signing_secret]",
        "alert_channel[endpoint_url]",
        "auth_json[content]",
        "oauth_link[callback_url]",
        "oauth_relink[callback_url]",
        "totp_code"
      ] do
    test "a submitted #{name} is not printed" do
      for value <- [URI.encode_query([{unquote(name), @secret}]), unquote(name) <> "=" <> @secret] do
        message = %Message{topic: "lv:page", event: "event", payload: %{"type" => "form", "event" => "save", "value" => value}}
        refute inspect(message) =~ @secret
      end
    end

    test "a decoded #{name} is not printed" do
      params = Query.decode(unquote(name) <> "=" <> @secret)
      refute params |> Phoenix.Logger.filter_values() |> inspect() =~ @secret
    end
  end

  test "ordinary submitted values stay readable" do
    message = %Message{topic: "lv:page", event: "event", payload: %{"value" => "filters%5Bstatus%5D=active"}}
    assert inspect(message) =~ "active"
  end
end
