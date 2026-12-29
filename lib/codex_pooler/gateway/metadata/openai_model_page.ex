defmodule CodexPooler.Gateway.Metadata.OpenAIModelPage do
  @moduledoc false

  alias CodexPooler.Gateway.OpenAICompatibility.Error

  @max_limit 10_000

  # Resolve the cursor in the caller's current, fully rendered catalog. This
  # keeps hidden and missing IDs indistinguishable and ties the sort to the
  # timestamp precision and model IDs the client actually sees.
  @spec build([map()], map()) :: {:ok, map()} | {:error, Error.reason()}
  def build(models, query) do
    with {:ok, limit} <- parse_limit(query),
         {:ok, order} <- parse_order(query),
         sorted = Enum.sort_by(models, &{&1["created"], &1["id"]}, order),
         {:ok, remaining} <- after_cursor(sorted, query) do
      {data, rest} = Enum.split(remaining, limit)

      {:ok,
       %{
         "object" => "list",
         "data" => data,
         "first_id" => List.first(data)["id"],
         "last_id" => List.last(data)["id"],
         "has_more" => rest != []
       }}
    end
  end

  defp parse_limit(%{"limit" => value}) do
    with true <- is_binary(value) and value =~ ~r/\A[0-9]{1,5}\z/,
         {limit, ""} when limit in 1..@max_limit <- Integer.parse(value) do
      {:ok, limit}
    else
      _invalid -> {:error, Error.invalid_request("limit must be an integer between 1 and #{@max_limit}", "limit")}
    end
  end

  defp parse_limit(_query), do: {:ok, @max_limit}

  defp parse_order(%{"order" => "asc"}), do: {:ok, :asc}
  defp parse_order(%{"order" => "desc"}), do: {:ok, :desc}
  defp parse_order(%{"order" => _invalid}), do: {:error, Error.invalid_request("order must be asc or desc", "order")}
  defp parse_order(_query), do: {:ok, :desc}

  defp after_cursor(models, %{"after" => cursor}) do
    case Enum.drop_while(models, &(&1["id"] != cursor)) do
      [_cursor | remaining] -> {:ok, remaining}
      [] -> {:error, Error.invalid_request("after must identify a visible model", "after")}
    end
  end

  defp after_cursor(models, _query), do: {:ok, models}
end
