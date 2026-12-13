defmodule CodexPooler.Gateway.Payloads.DeterministicDigestTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Gateway.Payloads.DeterministicDigest

  @key :crypto.hash(:sha256, "synthetic digest key")
  @large_bytes 4 * 1024 * 1024

  test "digests equal the ones taken over the materialized deterministic serialization" do
    for term <- terms() do
      serialized = :erlang.term_to_binary(term, [:deterministic])
      assert DeterministicDigest.hmac_sha256(@key, term) == :crypto.mac(:hmac, :sha256, @key, serialized)
      assert DeterministicDigest.sha256(term) == :crypto.hash(:sha256, serialized)
    end
  end

  test "a map is digested independently of the order its keys were inserted in" do
    keys = Enum.map(1..100, &"synthetic-key-#{&1}")
    forward = Map.new(keys, &{&1, &1})
    backward = keys |> Enum.reverse() |> Map.new(&{&1, &1})
    assert DeterministicDigest.hmac_sha256(@key, forward) == DeterministicDigest.hmac_sha256(@key, backward)
  end

  # `:crypto` flattens the data of one update into a temporary binary and runs
  # a large update on a dirty scheduler, so a request handed over whole is
  # copied once more inside the call, where no process accounts for it.
  for digest <- [:hmac_sha256, :sha256] do
    test "#{digest} hands :crypto bounded slices that add up to the serialization" do
      term = request(:binary.copy(<<"s">>, @large_bytes))
      session = :trace.session_create(__MODULE__, self(), [])

      try do
        for update <- [:mac_update, :hash_update], do: assert(1 == :trace.function(session, {:crypto, update, 2}, true, []))
        parent = self()

        worker =
          spawn_link(fn ->
            receive do: (:digest -> digest(unquote(digest), term))
            send(parent, :digested)
          end)

        assert 1 == :trace.process(session, worker, true, [:call])
        send(worker, :digest)
        assert_receive :digested, 30_000
        delivered = :trace.delivered(session, worker)
        assert_receive {:trace_delivered, ^worker, ^delivered}, 30_000
      after
        :trace.session_destroy(session)
      end

      sizes = update_sizes([])
      assert length(sizes) > div(@large_bytes, 20_000)
      assert Enum.max(sizes) <= 20_000
      assert Enum.sum(sizes) == byte_size(:erlang.term_to_binary(term, [:deterministic]))
    end
  end

  # No timing and no memory sampling: a process that never collects keeps the
  # handle of every reference-counted binary it created, so the list it
  # reports afterwards is exactly what the digest allocated.
  for digest <- [:hmac_sha256, :sha256] do
    test "#{digest} of a request holding a large binary allocates no copy of it" do
      assert large_binaries_created(fn large -> digest(unquote(digest), request(large)) end) == []
    end
  end

  test "the materialized serialization the digests replace does allocate a copy" do
    assert [size] = large_binaries_created(fn large -> :crypto.hash(:sha256, :erlang.term_to_binary(request(large), [:deterministic])) end)
    assert size >= @large_bytes
  end

  defp update_sizes(sizes) do
    receive do
      {:trace, _pid, :call, {:crypto, update, [_state, data]}} when update in [:mac_update, :hash_update] -> update_sizes([IO.iodata_length(data) | sizes])
    after
      0 -> sizes
    end
  end

  defp digest(:hmac_sha256, term), do: DeterministicDigest.hmac_sha256(@key, term)
  defp digest(:sha256, term), do: DeterministicDigest.sha256(term)

  defp request(large), do: {"synthetic-domain", @key, %{"model" => "synthetic-model", "input" => [%{"type" => "message", "content" => large}, %{"type" => "message", "content" => "synthetic"}]}}

  # Sizes of the binaries of at least half the large one that exist after `fun`
  # ran and are not the large one itself.
  defp large_binaries_created(fun) do
    parent = self()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          large = :binary.copy(<<"s">>, @large_bytes)
          {:binary, before} = Process.info(self(), :binary)
          _digest = fun.(large)
          {:binary, afterwards} = Process.info(self(), :binary)
          {:garbage_collection, collection} = Process.info(self(), :garbage_collection)
          known = MapSet.new(before, &elem(&1, 0))
          created = for {id, size, _references} <- afterwards, not MapSet.member?(known, id), size >= div(@large_bytes, 2), uniq: true, do: size
          send(parent, {:created, created, Keyword.fetch!(collection, :minor_gcs)})
        end,
        [:monitor, min_heap_size: 2_000_000, min_bin_vheap_size: 64_000_000]
      )

    assert_receive {:created, created, collections}, 30_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 30_000
    assert collections == 0, "the probe process collected, so its binary list is not what the digest allocated"
    created
  end

  defp terms do
    large = :binary.copy(<<"synthetic">>, 20_000)
    <<_skip::binary-size(7), slice::binary-size(100_000), _rest::binary>> = large

    [
      nil,
      "synthetic",
      [],
      %{},
      {"synthetic-domain", @key, %{"input" => [], "model" => "synthetic-model"}},
      %{"input" => [%{"type" => "message", "content" => large}, %{"type" => "message", "content" => slice}], "n" => 1.5, "flag" => true, "none" => nil, "count" => 12_345_678_901_234_567_890},
      Map.new(1..100, &{"synthetic-key-#{&1}", [&1, %{"nested" => Integer.to_string(&1)}]}),
      Enum.map(1..2_000, &%{"type" => "function_call_output", "call_id" => "synthetic-#{&1}", "output" => String.duplicate("synthetic line\n", rem(&1, 40))}),
      [large, slice, large | slice],
      {:synthetic, ~c"charlist", <<1::3>>, -1, 3.0e10}
    ]
  end
end
