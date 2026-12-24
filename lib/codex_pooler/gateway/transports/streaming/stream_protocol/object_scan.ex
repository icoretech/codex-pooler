defmodule CodexPooler.Gateway.Transports.Streaming.StreamProtocol.ObjectScan do
  @moduledoc false

  # Follows the braces of the JSON object an incomplete SSE block carries, as
  # `SSEParser.sse_field/2` assembles it: its `data:` lines once it has one,
  # before that the whole buffer. A stream may end an event without the blank
  # line, so its readers look for a complete object on every chunk. Assembling
  # and decoding costs everything retained; this reads each new byte once and
  # names the chunks where that can succeed.
  #
  # It never misses an object that decodes; the decode refuses the rest. `line`
  # counts the characters of `data:` matched at the start of a line.

  @type t :: %{
          mode: :direct | :data_lines,
          line: 0..4 | :payload | :ignored,
          value: :pending | :object | :string | :escape | :closed | :refused,
          depth: non_neg_integer(),
          carry: binary()
        }

  @spec new() :: t()
  def new, do: %{mode: :direct, line: 0, value: :pending, depth: 0, carry: ""}

  @spec advance(t(), binary()) :: t()
  def advance(scan, data), do: scan_lines(scan.carry <> data, %{scan | carry: ""})

  @doc "Whether the object may be complete. The start of a split character after it still has to be ruled out."
  @spec closed?(t()) :: boolean()
  def closed?(scan), do: scan.value == :closed and (scan.carry == "" or scan.line != :payload)

  @data_label "data:"
  defp scan_lines("", scan), do: scan
  defp scan_lines(_data, %{mode: :data_lines, value: :refused} = scan), do: scan
  defp scan_lines(data, %{line: :payload} = scan), do: scan_value(data, scan.value, scan.depth, scan)

  defp scan_lines(data, %{line: :ignored} = scan) do
    case :binary.match(data, "\n") do
      :nomatch -> scan
      {index, 1} -> data |> binary_part(index + 1, byte_size(data) - index - 1) |> scan_lines(%{scan | line: 0})
    end
  end

  defp scan_lines(<<"\n", rest::binary>>, scan), do: scan_lines(rest, %{scan | line: 0})
  defp scan_lines(<<char, rest::binary>>, %{line: 0} = scan) when char in 9..13 or char == ?\s, do: scan_lines(rest, scan)

  # Trimming also removes Unicode spaces; the start of one that the next chunk
  # may complete is carried over.
  defp scan_lines(<<char, _rest::binary>> = data, %{line: 0} = scan) when char >= 0x80 do
    case unicode_space(data) do
      {:space, rest} -> scan_lines(rest, scan)
      :partial -> %{scan | carry: data}
      :other -> scan_label(data, scan)
    end
  end

  defp scan_lines(data, scan), do: scan_label(data, scan)

  defp scan_label(<<char, rest::binary>> = data, %{line: matched, mode: mode} = scan) do
    cond do
      char != :binary.at(@data_label, matched) -> scan_lines(data, %{scan | line: if(mode == :direct, do: :payload, else: :ignored)})
      matched == byte_size(@data_label) - 1 and mode == :direct -> scan_lines(rest, %{scan | mode: :data_lines, line: :payload, value: :pending, depth: 0})
      matched == byte_size(@data_label) - 1 -> scan_lines(rest, %{scan | line: :payload})
      mode == :direct and scan.value in [:pending, :closed] -> scan_lines(rest, %{scan | line: matched + 1, value: :refused})
      true -> scan_lines(rest, %{scan | line: matched + 1})
    end
  end

  defp scan_value("", value, depth, scan), do: %{scan | value: value, depth: depth}
  defp scan_value(<<"\n", rest::binary>>, value, depth, scan) when value in [:string, :escape], do: scan_lines(rest, %{scan | line: 0, value: :refused, depth: depth})
  defp scan_value(<<"\n", rest::binary>>, value, depth, scan), do: scan_lines(rest, %{scan | line: 0, value: value, depth: depth})
  defp scan_value(<<?", rest::binary>>, :string, depth, scan), do: scan_value(rest, :object, depth, scan)
  defp scan_value(<<?\\, rest::binary>>, :string, depth, scan), do: scan_value(rest, :escape, depth, scan)
  defp scan_value(<<_char, rest::binary>>, value, depth, scan) when value in [:string, :escape], do: scan_value(rest, :string, depth, scan)
  defp scan_value(<<?", rest::binary>>, :object, depth, scan), do: scan_value(rest, :string, depth, scan)
  defp scan_value(<<?{, rest::binary>>, value, depth, scan) when value in [:object, :pending], do: scan_value(rest, :object, depth + 1, scan)
  defp scan_value(<<?}, rest::binary>>, :object, 1, scan), do: scan_value(rest, :closed, 0, scan)
  defp scan_value(<<?}, rest::binary>>, :object, depth, scan), do: scan_value(rest, :object, depth - 1, scan)
  defp scan_value(<<_char, rest::binary>>, :object, depth, scan), do: scan_value(rest, :object, depth, scan)
  defp scan_value(<<char, rest::binary>>, value, depth, scan) when value in [:pending, :closed] and (char in 9..13 or char == ?\s), do: scan_value(rest, value, depth, scan)
  defp scan_value(<<char, rest::binary>>, :pending, depth, scan) when char >= 0x80, do: scan_value(rest, :pending, depth, scan)

  defp scan_value(<<char, _rest::binary>> = data, :closed, depth, scan) when char >= 0x80 do
    case unicode_space(data) do
      {:space, rest} -> scan_value(rest, :closed, depth, scan)
      :partial -> %{scan | value: :closed, depth: depth, carry: data}
      :other -> refuse_value(data, scan)
    end
  end

  defp scan_value(data, _value, _depth, scan), do: refuse_value(data, scan)

  defp refuse_value(data, scan), do: scan_lines(data, %{scan | line: :ignored, value: :refused, depth: 0})

  @unicode_spaces for char <- 0x80..0xFFFF, char not in 0xD800..0xDFFF, String.trim(<<char::utf8>>) == "", do: <<char::utf8>>
  for space <- @unicode_spaces do
    defp unicode_space(<<unquote(space), rest::binary>>), do: {:space, rest}
  end

  for start <- @unicode_spaces |> Enum.flat_map(&Enum.map(1..(byte_size(&1) - 1), fn size -> binary_part(&1, 0, size) end)) |> Enum.uniq() do
    defp unicode_space(unquote(start)), do: :partial
  end

  defp unicode_space(_data), do: :other
end
