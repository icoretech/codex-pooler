defmodule CodexPooler.Gateway.OpenAICompatibility.ImageReferences do
  @moduledoc false

  alias CodexPooler.Gateway.OpenAICompatibility.Error
  alias Plug.Conn.Utils

  @max_images 16
  @prefixes %{
    "data:image/png;base64" => "image/png",
    "data:image/jpeg;base64" => "image/jpeg",
    "data:image/webp;base64" => "image/webp"
  }

  @spec validate(term(), term(), pos_integer()) :: :ok | {:error, Error.reason()}
  def validate([_ | _] = images, content_type, limit) when length(images) <= @max_images do
    with :ok <- require_json(content_type),
         {:ok, parts} <- preflight(images, limit, 0, []) do
      Enum.reduce_while(parts, :ok, &validate_part/2)
    end
  end

  def validate(_images, _content_type, _limit),
    do: {:error, Error.invalid_request("images must contain 1 to 16 inline images", "images")}

  defp require_json(content_type) when is_binary(content_type) do
    case Utils.content_type(content_type) do
      {:ok, "application", "json", _params} -> :ok
      _other -> {:error, Error.unsupported_parameter("images")}
    end
  end

  defp require_json(_content_type), do: {:error, Error.unsupported_parameter("images")}

  defp validate_part({mime, encoded, param}, :ok) do
    with {:ok, bytes} <- Base.decode64(encoded),
         true <- signature?(bytes, mime) do
      {:cont, :ok}
    else
      _invalid -> {:halt, invalid_url(param)}
    end
  end

  # Camera files may carry data after the image end, so only the label and the leading signature must agree.
  defp signature?(<<137, "PNG\r\n", 26, "\n", _rest::binary>>, "image/png"), do: true
  defp signature?(<<255, 216, 255, _rest::binary>>, "image/jpeg"), do: true
  defp signature?(<<"RIFF", _size::32, "WEBP", _rest::binary>>, "image/webp"), do: true
  defp signature?(_bytes, _mime), do: false

  # Bound the entire array before decoding any of it. Decode one image at a time
  # for validation and forward the original strings without re-encoding them.
  defp preflight([], _remaining, _index, parts), do: {:ok, Enum.reverse(parts)}

  defp preflight([%{"image_url" => url} = image | rest], remaining, index, parts)
       when map_size(image) == 1 and is_binary(url) do
    param = "images[#{index}].image_url"

    with [prefix, encoded] when encoded != "" and rem(byte_size(encoded), 4) == 0 <- :binary.split(url, ","),
         {:ok, mime} <- Map.fetch(@prefixes, prefix) do
      bytes = div(byte_size(encoded), 4) * 3 - padding(encoded)

      if bytes > remaining do
        {:error, Error.reason(413, "request_too_large", "decoded images must total at most 50 MiB", "images")}
      else
        preflight(rest, remaining - bytes, index + 1, [{mime, encoded, param} | parts])
      end
    else
      _invalid -> invalid_url(param)
    end
  end

  defp preflight(_images, _remaining, index, _parts),
    do: {:error, Error.invalid_request("each image must contain only an inline image_url", "images[#{index}]")}

  defp padding(encoded) do
    case binary_part(encoded, byte_size(encoded) - 2, 2) do
      "==" -> 2
      <<_, ?=>> -> 1
      _other -> 0
    end
  end

  defp invalid_url(param),
    do: {:error, Error.invalid_request("expected a base64 PNG, JPEG or WebP data URL", param)}
end
