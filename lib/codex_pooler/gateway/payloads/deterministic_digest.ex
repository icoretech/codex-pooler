defmodule CodexPooler.Gateway.Payloads.DeterministicDigest do
  @moduledoc """
  SHA-256 digests over the deterministic external term format of a term,
  computed without materializing that serialization.

  `:erlang.term_to_iovec/2` yields the bytes of `:erlang.term_to_binary/2` as
  an I/O vector whose large binaries are references into the term itself, and
  the vector is hashed in place, a bounded slice at a time. Building the
  serialization first allocated a second copy of the request for every digest:
  a request of tens of megabytes takes a hundred or more of them, and the
  copies stayed allocated until the request process next collected. The
  digests are byte-identical to the ones taken over
  `:erlang.term_to_binary(term, [:deterministic])`, so stored witnesses and
  claims keep matching.
  """

  # `:crypto` flattens the I/O data of one update into a temporary binary and
  # moves an update above this size to a dirty scheduler. Slices of at most
  # this size are hashed where they are, on the calling scheduler, and only
  # runs of small elements are ever joined.
  @slice_bytes 20_000

  @spec hmac_sha256(binary(), term()) :: <<_::256>>
  def hmac_sha256(key, term) when is_binary(key) do
    :hmac
    |> :crypto.mac_init(:sha256, key)
    |> update(:erlang.term_to_iovec(term, [:deterministic]), &:crypto.mac_update/2)
    |> :crypto.mac_final()
  end

  @doc "The HMAC of `prefix` followed by the serialization of `term`, for digests that carry a domain in front of it."
  @spec hmac_sha256(binary(), binary(), term()) :: <<_::256>>
  def hmac_sha256(key, prefix, term) when is_binary(key) and is_binary(prefix) do
    :hmac
    |> :crypto.mac_init(:sha256, key)
    |> :crypto.mac_update(prefix)
    |> update(:erlang.term_to_iovec(term, [:deterministic]), &:crypto.mac_update/2)
    |> :crypto.mac_final()
  end

  @spec sha256(term()) :: <<_::256>>
  def sha256(term) do
    :sha256
    |> :crypto.hash_init()
    |> update(:erlang.term_to_iovec(term, [:deterministic]), &:crypto.hash_update/2)
    |> :crypto.hash_final()
  end

  defp update(state, iovec, update) do
    {state, pending, _bytes} = Enum.reduce(iovec, {state, [], 0}, &update_element(&1, &2, update))
    flush(state, pending, update)
  end

  defp update_element(element, {state, pending, _bytes}, update) when byte_size(element) >= @slice_bytes,
    do: {state |> flush(pending, update) |> update_slices(element, update), [], 0}

  defp update_element(element, {state, pending, bytes}, update) when bytes + byte_size(element) > @slice_bytes,
    do: {flush(state, pending, update), [element], byte_size(element)}

  defp update_element(element, {state, pending, bytes}, _update),
    do: {state, [element | pending], bytes + byte_size(element)}

  defp flush(state, [], _update), do: state
  defp flush(state, pending, update), do: update.(state, Enum.reverse(pending))

  defp update_slices(state, <<slice::binary-size(@slice_bytes), rest::binary>>, update), do: state |> update.(slice) |> update_slices(rest, update)
  defp update_slices(state, <<>>, _update), do: state
  defp update_slices(state, rest, update), do: update.(state, rest)
end
