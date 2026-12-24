defmodule CodexPooler.Gateway.Transports.SSEParserIncrementalTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol.SSEParser

  @moduletag :sse_parser_incremental

  test "large event framing scans spans within a bounded reduction budget" do
    block = "event: response.output_item.done\ndata: " <> String.duplicate("A", 1_048_576)

    for newline <- ["\n", "\r", "\r\n"] do
      stream = String.replace(block, "\n", newline) <> newline <> newline
      parse = fn -> StreamProtocol.complete_sse_blocks(stream, bounded?: true) end
      parse.()
      {:reductions, before_count} = Process.info(self(), :reductions)
      result = parse.()
      {:reductions, after_count} = Process.info(self(), :reductions)

      assert result == {[block], ""}
      assert after_count - before_count < 500_000
    end
  end

  # Matching on the growing buffer makes the runtime copy all of it for the next
  # chunk; left alone, the buffer is reallocated only as it doubles.
  test "retention checks do not make the growing buffer be copied on every chunk" do
    text = String.duplicate("i", 16_383)

    limit = fn chunk, state ->
      {[], state} = StreamProtocol.complete_sse_blocks(state, chunk, bounded?: false)
      assert StreamProtocol.incomplete_sse_block_limit(state.buffer) == StreamProtocol.max_incomplete_terminal_sse_block_bytes()
      state
    end

    public = fn chunk, state ->
      {"", state} = StreamProtocol.normalize_public_openai_responses_sse_data(chunk, state)
      state
    end

    # A chunk that ends in a closing brace looks like the end of the terminal.
    for {open, chunk} <- [{~s("instructions":"), text <> "i"}, {~s("instructions":"), text <> "}"}, {~s("tools":[), ~s({"name":"#{binary_part(text, 0, 16_372)}"},{})}],
        chunks = List.duplicate(chunk, 128),
        label <- ["event: response.completed\n", ""],
        head = label <> ~s(data: {"type":"response.completed","response":{) <> open,
        {name, step, state} <- [{"limit", limit, StreamProtocol.new_sse_block_state()}, {"public Responses", public, StreamProtocol.public_openai_responses_stream_state()}] do
      {allocations, state} =
        Enum.map_reduce([head | chunks], state, fn chunk, state ->
          state = step.(chunk, state)
          {:binary.referenced_byte_size(state.buffer), state}
        end)

      assert byte_size(state.buffer) == IO.iodata_length([head | chunks])
      assert allocations |> Enum.uniq() |> length() <= 16, "#{name} copied the buffer for #{inspect({label, open, binary_part(chunk, byte_size(chunk), -1)})}"
    end
  end

  # A terminal may arrive without the blank line that ends it, so the public
  # stream looks for its end on every chunk. Looking must cost the chunk, not
  # everything retained: a chunk that ends in a closing brace used to assemble
  # and decode the whole buffer again.
  test "public Responses buffering work grows with the bytes received, wherever the chunks end" do
    object = ~s({"name":"tool","parameters":{"type":"object","properties":{}}})

    shapes = [
      {"objects", ~s(data: {"type":"response.completed","response":{"tools":[), object <> ","},
      {"text", ~s(data: {"type":"response.completed","response":{"instructions":"), String.duplicate("i", 60) <> "}"},
      {"refused object", ~s(data: {"type":"response.completed"}), object},
      {"refused lines", ~s(data: {"type":"response.completed",}), "\n: {}"},
      {"direct JSON", ~s({"type":"response.completed","response":{"tools":[), object <> ","},
      {"CRLF lines", ~s(event: response.completed\r\ndata: {"type":"response.completed","a":[), "\r\ndata: {}"},
      {"CR lines", ~s(event: response.completed\rdata: {"type":"response.completed","a":[), "\rdata: {}"},
      {"Unicode space before the label", ~s(\u00a0event: response.completed\n\u2003data: {"type":"response.completed","response":{"tools":[), object <> ","},
      {"Unicode space after the object", ~s(data: {"type":"response.completed",}\u2003), "\n\u3000: {}"}
    ]

    for {name, head, unit} <- shapes do
      # Each chunk ends in a closing brace and starts with the rest of its unit.
      keep = byte_size(String.trim_trailing(unit, ","))
      <<first::binary-size(^keep), rest::binary>> = unit
      chunk = rest <> String.duplicate(unit, 63) <> first

      work = fn count ->
        :erlang.garbage_collect()
        {:reductions, before_count} = Process.info(self(), :reductions)

        state =
          Enum.reduce([head <> first | List.duplicate(chunk, count)], StreamProtocol.public_openai_responses_stream_state(), fn chunk, state ->
            {"", state} = StreamProtocol.normalize_public_openai_responses_sse_data(chunk, state)
            state
          end)

        {:reductions, after_count} = Process.info(self(), :reductions)
        assert byte_size(state.buffer) == byte_size(head <> first) + count * byte_size(chunk)
        after_count - before_count
      end

      work.(8)
      assert work.(256) < 6 * work.(64), "#{name} work grew faster than the bytes received"
    end
  end

  # The native routes only observe the stream and keep the bytes they need for
  # that. Counts what each chunk reallocates, since a copy costs no reductions.
  test "native observation neither rescans nor recopies a large event, whatever its line endings" do
    for newline <- ["\n", "\r\n", "\r"], {label, chunks, limit} <- [{"response.completed", 1_200, 67_108_864}, {"response.output_text.delta", 1_900, 8_388_608}] do
      size = if limit > 8_388_608, do: 40_000, else: 4_000
      chunk = "data: " <> String.duplicate("i", size - 6 - byte_size(newline)) <> newline

      work = fn count ->
        :erlang.garbage_collect()
        {:reductions, before_count} = Process.info(self(), :reductions)

        {allocations, state} =
          Enum.map_reduce(["event: " <> label <> newline | List.duplicate(chunk, count)], SSEParser.new_observation_state(), fn chunk, state ->
            {[], state} = SSEParser.observe_blocks(state, chunk)
            assert :binary.referenced_byte_size(state.buffer) <= limit
            {:binary.referenced_byte_size(state.buffer), state}
          end)

        {:reductions, after_count} = Process.info(self(), :reductions)
        assert SSEParser.observation_metadata(state).residue_bytes == byte_size("event: " <> label) + count * byte_size(chunk)
        {after_count - before_count, allocations |> Enum.dedup() |> length()}
      end

      work.(8)
      {quarter, _allocations} = work.(div(chunks, 4))
      {whole, allocations} = work.(chunks)
      assert whole < 6 * quarter, "#{label} with #{inspect(newline)} rescanned what it retains"
      assert allocations < 60, "#{label} with #{inspect(newline)} copied its buffer #{allocations} times"
    end
  end

  test "native observation does not copy the rest of a chunk for every event in it" do
    event = "data: " <> String.duplicate("x", 200)
    chunk = String.duplicate(event <> "\n\n", 1_000)
    {parts, _state} = SSEParser.observe_blocks(SSEParser.new_observation_state(), chunk)

    assert length(parts) == 1_000
    assert Enum.all?(parts, fn {:block, block, "\n\n"} -> block == event and :binary.referenced_byte_size(block) == byte_size(chunk) end)
  end

  test "native observation takes its budget from the whole first line, however it is padded or split" do
    padding = String.duplicate(" ", 1_100)
    over_ordinary = String.duplicate("y", 9 * 1_048_576)
    observe = fn chunks -> chunks |> Enum.map_reduce(SSEParser.new_observation_state(), &SSEParser.observe_blocks(&2, &1)) |> elem(0) |> List.flatten() end

    assert [{:overflow, _raw, 8_388_608} | _rest] = observe.(["event: response.output_text.delta" <> padding, "\ndata: ", over_ordinary, "\n\n"])
    assert [{:block, _block, "\n\n"}] = observe.(["event: response.completed" <> padding, "\ndata: ", over_ordinary, "\n\n"])

    # A space of several bytes, cut by the chunk, is still a space.
    for spaces <- [1, 400] do
      wide = String.duplicate("\u2003", spaces)
      {head, tail} = String.split_at(wide, -1)
      <<first, rest::binary>> = tail
      assert [{:block, _block, "\n\n"}] = observe.(["data:" <> head <> <<first>>, rest, "{" <> over_ordinary, "\n\n"])
    end
  end

  test "an event label that is not valid text names no public event" do
    for label <- [<<0xFF>>, "response.completed" <> <<0x80>>] do
      state = StreamProtocol.public_openai_responses_stream_state()
      assert {output, _state} = StreamProtocol.normalize_public_openai_responses_sse_data("event: " <> label <> ~s(\ndata: {"id":"synthetic"}\n\n), state)
      assert String.valid?(output)
      refute output =~ "synthetic"
    end
  end

  # A provider can keep the connection open after a terminal without its blank
  # line, so the client gets it on the byte that completes it.
  test "public Responses recognizes a complete terminal on its last byte without a blank line" do
    text = ~S(braces }{ quote \" backslash \\ data: {} \u007d é)
    json = ~s({"type":"response.completed","response":{"id":"resp_last_byte_terminal","status":"completed","output":[],"instructions":"#{text}"}})
    [first, last] = String.split(json, ~s("output":), parts: 2)
    split = first <> "\ndata: " <> ~s("output":) <> last

    for terminal <- [
          "event: response.completed\ndata: " <> json,
          "data:" <> json,
          json,
          ": {}\nevent: response.completed\ndata: " <> split,
          "event: response.completed\r\n data: " <> json,
          "event: response.completed\nid: {}\ndata: \ndata: " <> json,
          "event: response.completed\n\u2003\u00a0data:\u3000" <> json
        ],
        chunks <- [for(<<byte <- terminal>>, do: <<byte>>), [terminal], Regex.split(~r/(?<=})/, terminal, trim: true)] do
      {early, [final]} = Enum.split(chunks, -1)

      state =
        Enum.reduce(early, StreamProtocol.public_openai_responses_stream_state(), fn chunk, state ->
          assert {"", state} = StreamProtocol.normalize_public_openai_responses_sse_data(chunk, state)
          state
        end)

      assert {output, state} = StreamProtocol.normalize_public_openai_responses_sse_data(final, state)
      assert output =~ "event: response.completed\n"
      assert output =~ "resp_last_byte_terminal"
      assert state.terminal_kind == :completed
    end
  end

  test "an incomplete block keeps the budget its first line selects" do
    ordinary = StreamProtocol.max_incomplete_sse_block_bytes()
    terminal = StreamProtocol.max_incomplete_terminal_sse_block_bytes()
    padding = String.duplicate("i", 4_096)

    for {head, limit} <- [
          {"event: response.output_text.delta\ndata: {", ordinary},
          {"event: response.output_text.delta\r\ndata: {", ordinary},
          {"data: [", ordinary},
          {"event: response.completed\ndata: {", terminal},
          {"event: response.unknown\ndata: {", terminal},
          {"data: {", terminal},
          {"{", terminal},
          {": comment", terminal},
          {"event: response.output_text.delta", terminal}
        ] do
      assert StreamProtocol.incomplete_sse_block_limit(head) == limit
      assert StreamProtocol.incomplete_sse_block_limit(head <> padding) == limit
    end
  end

  # Reference copy of the pre-incremental implementation (single-pass CRLF
  # replace, full rescan per call). The incremental three-arity form must be
  # observationally identical for every stream without a bare CR adjacent to a
  # CRLF pair, under every chunking.
  defp reference_complete_sse_blocks(data, bounded?) do
    data = String.replace(data, "\r\n", "\n")

    if String.contains?(data, "\n\n") do
      parts = String.split(data, "\n\n")
      ends_with_separator? = String.ends_with?(data, "\n\n")

      {complete, buffer} =
        if ends_with_separator? do
          {parts, ""}
        else
          {Enum.drop(parts, -1), List.last(parts) || ""}
        end

      {Enum.reject(complete, &(&1 == "")), reference_bound(buffer, bounded?)}
    else
      {[], reference_bound(data, bounded?)}
    end
  end

  defp reference_bound(buffer, false), do: buffer

  defp reference_bound(buffer, true) do
    if byte_size(buffer) > StreamProtocol.max_incomplete_sse_block_bytes(), do: "", else: buffer
  end

  defp fold_incremental(chunks, bounded?) do
    {blocks, state} =
      Enum.reduce(chunks, {[], StreamProtocol.new_sse_block_state()}, fn chunk, {blocks, state} ->
        {new_blocks, state} =
          StreamProtocol.complete_sse_blocks(state, chunk, bounded?: bounded?)

        {blocks ++ new_blocks, state}
      end)

    {blocks, state.buffer}
  end

  defp fold_reference(chunks, bounded?) do
    Enum.reduce(chunks, {[], ""}, fn chunk, {blocks, residue} ->
      {new_blocks, residue} = reference_complete_sse_blocks(residue <> chunk, bounded?)
      {blocks ++ new_blocks, residue}
    end)
  end

  defp random_stream(rng) do
    {event_count, rng} = rand_range(rng, 1, 8)

    {events, rng} =
      Enum.map_reduce(1..event_count, rng, fn _index, rng ->
        {newline, rng} = rand_pick(rng, ["\n", "\r\n"])
        {label?, rng} = rand_pick(rng, [true, false])
        {payload_size, rng} = rand_range(rng, 0, 2_000)
        {payload, rng} = rand_alnum(rng, payload_size)
        {line_count, rng} = rand_range(rng, 1, 3)

        label = if label?, do: "event: response.output_text.delta" <> newline, else: ""

        data_lines =
          Enum.map_join(1..line_count, "", fn line ->
            ~s(data: {"type":"response.output_text.delta","line":#{line},"delta":"#{payload}"}) <>
              newline
          end)

        {label <> data_lines <> newline, rng}
      end)

    {trailing?, rng} = rand_pick(rng, [true, false])

    {tail, rng} =
      if trailing? do
        {tail_size, rng} = rand_range(rng, 1, 400)
        {tail_payload, rng} = rand_alnum(rng, tail_size)
        {"data: {\"incomplete\":\"" <> tail_payload, rng}
      else
        {"", rng}
      end

    {IO.iodata_to_binary(events) <> tail, rng}
  end

  defp random_mixed_ending_stream(rng) do
    delimiters = [
      "\n\n",
      "\n\r",
      "\n\r\n",
      "\r\r",
      "\r\r\n",
      "\r\n\n",
      "\r\n\r",
      "\r\n\r\n"
    ]

    {event_count, rng} = rand_range(rng, 1, 8)

    {events, rng} =
      Enum.map_reduce(1..event_count, rng, fn event_index, rng ->
        {label?, rng} = rand_pick(rng, [true, false])
        {line_count, rng} = rand_range(rng, 1, 3)
        {delimiter, rng} = rand_pick(rng, delimiters)

        {data_lines, rng} =
          Enum.map_reduce(1..line_count, rng, fn line_index, rng ->
            {payload_size, rng} = rand_range(rng, 0, 300)
            {payload, rng} = rand_alnum(rng, payload_size)

            {~s(data: {"event":#{event_index},"line":#{line_index},"value":"#{payload}"}), rng}
          end)

        {raw_lines, canonical_lines, rng} =
          if label? do
            {line_ending, rng} = rand_pick(rng, ["\n", "\r", "\r\n"])
            label = "event: response.output_text.delta"

            {[label, line_ending | Enum.intersperse(data_lines, line_ending)], [label | data_lines], rng}
          else
            {line_ending, rng} = rand_pick(rng, ["\n", "\r", "\r\n"])
            {Enum.intersperse(data_lines, line_ending), data_lines, rng}
          end

        event = IO.iodata_to_binary([raw_lines, delimiter])
        canonical = Enum.join(canonical_lines, "\n")
        {{event, canonical}, rng}
      end)

    {tail?, rng} = rand_pick(rng, [true, false])

    {tail, rng} =
      if tail? do
        {payload_size, rng} = rand_range(rng, 1, 200)
        {payload, rng} = rand_alnum(rng, payload_size)
        {"data: {\"incomplete\":\"" <> payload, rng}
      else
        {"", rng}
      end

    stream = events |> Enum.map(&elem(&1, 0)) |> IO.iodata_to_binary()
    expected = Enum.map(events, &elem(&1, 1))

    {stream <> tail, expected, tail, rng}
  end

  defp random_chunking(rng, stream) do
    size = byte_size(stream)

    if size == 0 do
      {[""], rng}
    else
      {cut_count, rng} = rand_range(rng, 0, min(size - 1, 24))

      {cuts, rng} =
        Enum.map_reduce(1..max(cut_count, 1), rng, fn _index, rng ->
          rand_range(rng, 1, size - 1)
        end)

      cuts = if cut_count == 0, do: [], else: cuts

      boundaries = Enum.sort(Enum.uniq([0 | cuts] ++ [size]))

      chunks =
        boundaries
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [from, to] -> binary_part(stream, from, to - from) end)

      {chunks, rng}
    end
  end

  defp rand_range(rng, low, high) do
    {value, rng} = :rand.uniform_s(high - low + 1, rng)
    {low + value - 1, rng}
  end

  defp rand_pick(rng, choices) do
    {index, rng} = rand_range(rng, 0, length(choices) - 1)
    {Enum.at(choices, index), rng}
  end

  @alnum ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

  defp rand_alnum(rng, size) do
    {chars, rng} =
      Enum.map_reduce(0..size//1, rng, fn _index, rng ->
        {index, rng} = rand_range(rng, 0, length(@alnum) - 1)
        {Enum.at(@alnum, index), rng}
      end)

    {List.to_string(Enum.drop(chars, 1)), rng}
  end

  test "incremental parsing matches the reference for random streams and chunkings" do
    rng = :rand.seed_s(:exsss, {20_260_729, 8, 15})

    Enum.reduce(1..200, rng, fn iteration, rng ->
      {stream, rng} = random_stream(rng)
      {chunks, rng} = random_chunking(rng, stream)

      {reference_blocks, reference_residue} = fold_reference(chunks, false)
      {incremental_blocks, incremental_residue} = fold_incremental(chunks, false)

      assert incremental_blocks == reference_blocks,
             "iteration #{iteration}: block mismatch for chunking #{inspect(Enum.map(chunks, &byte_size/1))}"

      assert incremental_residue == reference_residue,
             "iteration #{iteration}: residue mismatch"

      rng
    end)
  end

  test "incremental parsing emits every valid pair of SSE line endings" do
    delimiters = [
      "\n\n",
      "\n\r",
      "\n\r\n",
      "\r\r",
      "\r\r\n",
      "\r\n\n",
      "\r\n\r",
      "\r\n\r\n"
    ]

    for delimiter <- delimiters do
      stream = "data: x" <> delimiter
      chunks = for <<byte::binary-size(1) <- stream>>, do: byte

      assert {["data: x"], ""} = fold_incremental([stream], false)
      assert fold_incremental(chunks, false) == fold_incremental([stream], false)
    end
  end

  test "incremental parsing consumes an LF that continues an emitted trailing CR" do
    state = StreamProtocol.new_sse_block_state()

    assert {["data: x"], state} =
             StreamProtocol.complete_sse_blocks(state, "data: x\r\r", bounded?: false)

    assert state.buffer == ""
    assert state.skip_leading_lf?

    assert {["data: y"], state} =
             StreamProtocol.complete_sse_blocks(
               state,
               "\ndata: y\n\n",
               bounded?: false
             )

    assert state == StreamProtocol.new_sse_block_state()
  end

  test "incremental parsing is chunking independent" do
    rng = :rand.seed_s(:exsss, {20_260_729, 16, 23})

    Enum.reduce(1..100, rng, fn _iteration, rng ->
      {stream, rng} = random_stream(rng)
      {chunks_a, rng} = random_chunking(rng, stream)
      {chunks_b, rng} = random_chunking(rng, stream)

      assert fold_incremental(chunks_a, false) == fold_incremental(chunks_b, false)
      assert fold_incremental([stream], false) == fold_incremental(chunks_a, false)

      rng
    end)
  end

  test "mixed CR, LF, and CRLF multiline streams are chunking independent" do
    rng = :rand.seed_s(:exsss, {20_260_814, 8, 14})

    Enum.reduce(1..200, rng, fn iteration, rng ->
      {stream, expected_blocks, expected_residue, rng} = random_mixed_ending_stream(rng)
      {chunks, rng} = random_chunking(rng, stream)

      assert {expected_blocks, expected_residue} == fold_incremental([stream], false)

      assert {expected_blocks, expected_residue} == fold_incremental(chunks, false),
             "iteration #{iteration}: mixed-ending parse diverged for chunking " <>
               inspect(Enum.map(chunks, &byte_size/1))

      rng
    end)
  end

  test "single-byte chunking crosses every junction identically" do
    stream =
      ~s(event: response.created\r\ndata: {"type":"response.created"}\r\n\r\n) <>
        ~s(data: {"type":"response.output_text.delta","delta":"ab"}\n\n) <>
        ~s(data: {"trailing":"incomplete)

    chunks = for <<byte::binary-size(1) <- stream>>, do: byte

    assert fold_incremental(chunks, false) == fold_reference(chunks, false)
    assert fold_incremental(chunks, false) == fold_incremental([stream], false)
  end

  test "separator split across the residue junction is still detected" do
    for {first, second} <- [
          {"data: a\n", "\ndata: b\n\n"},
          {"data: a", "\n\ndata: b\n\n"},
          {"data: a\r", "\ndata: b\r\n\r\n"},
          {"data: a\r\n", "\r\ndata: b\r\n\r\n"},
          # A retained CR tail pairing with a bare LF chunk: dropping the
          # ends_with?(residue, "\r") junction guard withholds this block.
          {"data: a\r\n\r", "\n"}
        ] do
      assert fold_incremental([first, second], false) ==
               fold_reference([first, second], false)
    end
  end

  test "a partially collapsed CR run cannot hide a separator across chunks" do
    # "\n\r\r\n" single-pass collapses to "\n\r\n"; the fixpoint collapse
    # reaches "\n\n" and splits. The retained-residue invariant depends on it.
    chunks = ["data: a\n\r\r", "\ndata: b\n\n"]

    {blocks, residue} = fold_incremental(chunks, false)

    assert blocks == ["data: a", "data: b"]
    assert residue == ""

    assert {["data: a", "data: b"], ""} =
             StreamProtocol.complete_sse_blocks("data: a\n\r\r\ndata: b\n\n", bounded?: false)
  end

  defp random_public_stream(rng) do
    created =
      ~s(event: response.created\ndata: {"type":"response.created","response":{"id":"resp_prop"}}\n\n)

    {delta_count, rng} = rand_range(rng, 0, 4)

    {deltas, rng} =
      Enum.map_reduce(0..delta_count//1, rng, fn index, rng ->
        {embed_marker?, rng} = rand_pick(rng, [true, false])
        {payload_size, rng} = rand_range(rng, 0, 600)
        {payload, rng} = rand_alnum(rng, payload_size)

        payload =
          if embed_marker?,
            do: payload <> "response.completed response.incomplete " <> payload,
            else: payload

        {~s(data: {"type":"response.output_text.delta","delta":"#{payload} #{index}"}\n\n), rng}
      end)

    {tail_kind, rng} = rand_pick(rng, [:none, :separator_terminal, :bare_terminal, :partial])

    {tail, rng} =
      case tail_kind do
        :none ->
          {"", rng}

        :separator_terminal ->
          {~s(event: response.completed\ndata: {"type":"response.completed","response":{"id":"resp_prop","status":"completed"}}\n\n), rng}

        :bare_terminal ->
          {~s(event: response.completed\ndata: {"type":"response.completed","response":{"id":"resp_prop","status":"completed"}}), rng}

        :partial ->
          {partial_size, rng} = rand_range(rng, 1, 300)
          {partial, rng} = rand_alnum(rng, partial_size)
          {~s(data: {"type":"response.output_text.delta","delta":"#{partial}), rng}
      end

    {created <> IO.iodata_to_binary(deltas) <> tail, rng}
  end

  defp fold_public_normalizer(chunks) do
    {outputs, state} =
      Enum.map_reduce(chunks, StreamProtocol.public_openai_responses_stream_state(), fn chunk, state ->
        StreamProtocol.normalize_public_openai_responses_sse_data(chunk, state)
      end)

    summary =
      state
      |> StreamProtocol.PublicResponses.summary_metadata()
      |> Map.drop(["source_chunk_count"])

    {IO.iodata_to_binary(outputs), state.buffer, state.terminal_kind, summary}
  end

  test "public responses normalization is chunking independent with embedded markers" do
    rng = :rand.seed_s(:exsss, {20_260_729, 42, 57})

    Enum.reduce(1..80, rng, fn iteration, rng ->
      {stream, rng} = random_public_stream(rng)
      {chunks, rng} = random_chunking(rng, stream)

      single_shot = fold_public_normalizer([stream])
      chunked = fold_public_normalizer(chunks)

      assert chunked == single_shot,
             "iteration #{iteration}: chunked public normalization diverged for " <>
               "chunking #{inspect(Enum.map(chunks, &byte_size/1))}"

      rng
    end)
  end

  test "public responses terminal handling is chunking independent at every terminal position" do
    created =
      ~s(event: response.created\ndata: {"type":"response.created","response":{"id":"resp_terminal_positions"}}\n\n)

    terminal =
      ~s(event: response.completed\ndata: {"type":"response.completed","response":{"id":"resp_terminal_positions","status":"completed"}}\n\n)

    partial = ~s(data: {"type":"response.output_text.delta","delta":"partial)

    for chunks <- [
          [created <> terminal <> partial],
          [created, terminal <> partial],
          [created <> terminal, partial],
          [created, terminal, partial]
        ] do
      assert fold_public_normalizer(chunks) ==
               fold_public_normalizer([created <> terminal <> partial])
    end
  end

  test "adversarial CR runs collapse to the separator fixpoint in linear time" do
    cr_run = String.duplicate("\r", 200_000)

    {elapsed_us, {blocks, residue}} =
      :timer.tc(fn ->
        StreamProtocol.complete_sse_blocks(
          "data: a" <> cr_run <> "\ndata: b\n\n",
          bounded?: false
        )
      end)

    assert blocks == ["data: a", "data: b"]
    assert residue == ""

    # One collapse pass, not one scan per CR: the pre-fix fixpoint loop needed
    # minutes here.
    assert elapsed_us < 5_000_000

    assert {["data: a"], ""} =
             StreamProtocol.complete_sse_blocks("data: a\r\r\r\r\r\n\n", bounded?: false)
  end

  test "bounded incremental accumulation drops an oversized residue like the reference" do
    cap = StreamProtocol.max_incomplete_sse_block_bytes()
    piece = "data: " <> String.duplicate("x", 1_048_576)
    chunks = List.duplicate(piece, div(cap, byte_size(piece)) + 2)

    {incremental_blocks, incremental_residue} = fold_incremental(chunks, true)
    {reference_blocks, reference_residue} = fold_reference(chunks, true)

    assert incremental_blocks == reference_blocks
    assert incremental_residue == reference_residue
    assert incremental_blocks == []

    # The accumulated residue crossed the bound mid-fold and was dropped, so
    # only the post-drop refill survives instead of the full accumulation.
    assert byte_size(incremental_residue) == byte_size(piece)
  end
end
