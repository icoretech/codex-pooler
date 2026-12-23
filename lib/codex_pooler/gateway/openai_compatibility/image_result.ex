defmodule CodexPooler.Gateway.OpenAICompatibility.ImageResult do
  @moduledoc false

  @spec encoded_image?(term(), :any | String.t()) :: boolean()
  def encoded_image?(encoded, mime \\ :any)

  def encoded_image?(encoded, mime) when is_binary(encoded) and encoded != "" do
    case Base.decode64(encoded) do
      {:ok, bytes} -> plausible_image?(bytes, mime)
      :error -> false
    end
  end

  def encoded_image?(_encoded, _mime), do: false

  defp plausible_image?(<<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", width::32, height::32, header::binary-size(5), crc::32, chunks::binary>>, mime)
       when mime in [:any, "image/png"] and width > 0 and height > 0,
       do:
         :erlang.crc32(<<"IHDR", width::32, height::32, header::binary>>) == crc and
           png_chunks?(chunks, false)

  defp plausible_image?(<<255, 216, 255, rest::binary>>, mime) when mime in [:any, "image/jpeg"] and byte_size(rest) > 8,
    do: binary_part(rest, byte_size(rest) - 2, 2) == <<255, 217>>

  defp plausible_image?(<<"RIFF", size::32-little, "WEBP", kind::binary-size(4), chunk_size::32-little, rest::binary>>, mime)
       when mime in [:any, "image/webp"] and kind in ["VP8 ", "VP8L", "VP8X"] and chunk_size > 0,
       do: size == byte_size(rest) + 12 and byte_size(rest) >= chunk_size

  defp plausible_image?(_bytes, _mime), do: false

  defp png_chunks?(<<0::32, "IEND", crc::32>>, true), do: crc == :erlang.crc32("IEND")

  defp png_chunks?(<<size::32, type::binary-size(4), rest::binary>>, data?)
       when byte_size(rest) >= size + 4 do
    <<data::binary-size(^size), crc::32, tail::binary>> = rest

    :erlang.crc32(type <> data) == crc and
      png_chunks?(tail, data? or (type == "IDAT" and size > 0))
  end

  defp png_chunks?(_invalid, _data?), do: false
end
