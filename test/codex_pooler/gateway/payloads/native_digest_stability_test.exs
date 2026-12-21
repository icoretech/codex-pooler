defmodule CodexPooler.Gateway.Payloads.NativeDigestStabilityTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Accounting.ClientRetry
  alias CodexPooler.Gateway.Payloads.{NativeCodexTurnMetadata, NativeMailboxContinuation, NativeTurnContinuation, RequestOptions, WebsocketTurnIdentity}

  # The native claims, replay witnesses and mailbox witnesses are compared with
  # values stored by earlier requests and by other replicas, so a digest that
  # moves breaks duplicate detection and continuation proofs. These values were
  # produced by the computation that serialized the whole term with
  # `:erlang.term_to_binary/2` before hashing it; the streamed computation must
  # keep every one of them.
  @golden %{
    "plain" => "8edd51a42d46f40854737597287162eb29b72f9fc8f3b4cc16ba428cc4decc9c",
    "lite_marked" => "95e6d8e44ce236658717ea19577f9a33b25b334ace2873b4a7280f62f27f1805",
    "async_metadata" => "ed128c49b9ef2842a4fbe3645624db7782a369f96bb061354852f4b3c4ecae1d",
    "anchored" => "16369c86480d88ffd735b6b3de70133247ae628c94138f3346c1f08c8c8a62a1",
    "mailbox" => "d68c86cdb8aab6f6adcbf2677462d05759df944acc5aa5f0d53f6a0155cb1e62"
  }

  @semantic :crypto.hash(:sha256, "synthetic digest stability turn")
  @lite_marker "ws_request_header_x_openai_internal_codex_responses_lite"

  for {name, _digest} <- @golden do
    test "#{name} request keeps every stored digest" do
      assert fingerprint(unquote(name), WebsocketTurnIdentity, NativeMailboxContinuation) == Map.fetch!(@golden, unquote(name))
    end
  end

  test "the variants are distinct requests" do
    fingerprints = for {name, _digest} <- @golden, do: fingerprint(name, WebsocketTurnIdentity, NativeMailboxContinuation)
    assert length(Enum.uniq(fingerprints)) == map_size(@golden)
  end

  test "the mailbox request carries mailbox witnesses and the anchored one a tail digest" do
    witness = ClientRetry.original_witness!(:crypto.hash(:sha256, "synthetic current request"), 1)
    options = RequestOptions.build(%{}, "/backend-api/codex/responses", %{})
    assert [_first | _rest] = NativeMailboxContinuation.attach(witness, @semantic, payload("mailbox"), options).mailbox
    assert {:ok, <<_::256>>} = WebsocketTurnIdentity.replay_tail_digest(@semantic, payload("anchored"))
    assert {:ok, [_one | _more]} = WebsocketTurnIdentity.grown_resend_candidates(@semantic, payload("plain"))
  end

  # Rows, claims and owners on other replicas hold these four digests of a
  # compaction item; they too were produced over the whole serialization.
  test "a compaction item keeps every digest taken of it" do
    item = %{"type" => "compaction", "id" => "cmp_synthetic", "encrypted_content" => String.duplicate("synthetic-encrypted-content", 2_000)}
    user = %{"type" => "message", "role" => "user", "content" => [%{"type" => "input_text", "text" => "synthetic"}]}
    {position, 2} = NativeTurnContinuation.progress_position({item, 2})
    {:post_compaction_resume, anchor} = NativeTurnContinuation.turn_role(%{"input" => [user, item]})
    digests = [NativeTurnContinuation.progress_digest({item, 2}), position, anchor, NativeCodexTurnMetadata.compaction_item_digest(item)]

    assert Enum.map(digests, &Base.encode16(&1, case: :lower)) == [
             "fc75f69dfdc37065e59b0629b0cdc9baeb49fb016e716abb5d8cc6083a4e0187",
             "6a0cb93377ac27ab05331268b67e0b487c02bac9876655a49e0b20aff866b635",
             "c4c45b4e1a2d99b6b7914148c57f1ab4416118b0161bf16cd8b852c541fdaafb",
             "666e9c878fb7701cdaf399b5d8a70b8eaa8816bb8cb26223ff0a770526ab3ae2"
           ]
  end

  test "a detached progress equals the original and references none of its frame" do
    item = %{"type" => "compaction", "encrypted_content" => String.duplicate("e", 100), "nested" => [%{"text" => String.duplicate("n", 100)}, 1, nil, true]}
    frame = CodexPooler.JSON.encode!(%{"padding" => String.duplicate("p", 100_000), "item" => item})
    %{"item" => decoded} = CodexPooler.JSON.decode!(frame)
    assert :binary.referenced_byte_size(decoded["encrypted_content"]) > 100_000

    assert {detached, 3} = NativeTurnContinuation.detach_progress({decoded, 3})
    assert detached == item
    assert :binary.referenced_byte_size(detached["encrypted_content"]) == 100
    assert :binary.referenced_byte_size(hd(detached["nested"])["text"]) == 100
    # Carried to the next frame it is not copied again.
    {again, 3} = NativeTurnContinuation.detach_progress({detached, 3})
    assert :erts_debug.same(again["encrypted_content"], detached["encrypted_content"])
    for pivot <- [nil, {:synthetic_window, 1}], do: assert(NativeTurnContinuation.detach_progress({pivot, 0}) == {pivot, 0})
  end

  @doc false
  def fingerprint(name, identity, mailbox) do
    payload = payload(name)
    marked = put_in(payload, ["client_metadata", @lite_marker], "true")
    witness = ClientRetry.original_witness!(:crypto.hash(:sha256, "synthetic current request"), 1)

    results = [
      identity.replay_claim_digest(@semantic, payload),
      identity.replay_tail_digest(@semantic, payload),
      identity.replay_claim_alternates(@semantic, payload),
      identity.replay_claim_alternates_of_variants(@semantic, [payload, marked]),
      identity.grown_resend_candidates(@semantic, payload),
      identity.grown_resend_candidates_of_variants(@semantic, [payload, marked]),
      identity.http_resume_input_digest(@semantic, payload["input"]),
      Enum.map(payload["input"], &identity.completed_item_digest/1),
      identity.request_claim_key(@semantic, payload),
      identity.compaction_claim_key(@semantic, payload),
      identity.native_compaction_claim_key(@semantic, payload),
      identity.remote_compaction_claim_key(@semantic, @semantic, payload),
      identity.kind_claim_key(@semantic, payload, "prewarm"),
      mailbox.attach(witness, @semantic, payload, RequestOptions.build(%{}, "/backend-api/codex/responses", %{})).mailbox
    ]

    :sha256 |> :crypto.hash(:erlang.term_to_binary(results, [:deterministic])) |> Base.encode16(case: :lower)
  end

  defp payload("plain"), do: base(history(), %{"x-codex-turn-metadata" => document()})
  defp payload("lite_marked"), do: base(history(), %{"x-codex-turn-metadata" => document(), @lite_marker => "true", "x-codex-ws-stream-request-start-ms" => "5"})
  defp payload("async_metadata"), do: base(history(), %{"x-codex-turn-metadata" => CodexPooler.JSON.encode!(Map.put(document(), "workspaces", [%{"root" => "/synthetic-workspace"}]))})
  defp payload("anchored"), do: history() |> Enum.take(-2) |> base(%{"x-codex-turn-metadata" => document()}) |> Map.put("previous_response_id", "resp_synthetic_anchor_0001")
  defp payload("mailbox"), do: base(history() ++ Enum.flat_map(1..3, &[call(&1), reasoning(&1), commentary(&1), result(&1), mail(&1)]), %{"x-codex-turn-metadata" => Map.put(document(), "workspaces", [%{"root" => "/synthetic-workspace"}])})

  defp base(input, metadata), do: %{"type" => "response.create", "model" => "synthetic-model", "instructions" => "synthetic instructions", "stream" => true, "store" => false, "tools" => [%{"type" => "function", "name" => "synthetic_tool", "parameters" => %{"type" => "object"}}], "input" => input, "client_metadata" => metadata}
  defp document, do: %{"turn_id" => "synthetic-turn", "request_kind" => "turn", "agent_name" => "/root", "thread_id" => "synthetic-thread"}
  defp history, do: [%{"type" => "message", "role" => "user", "content" => [%{"type" => "input_text", "text" => "synthetic"}, %{"type" => "input_image", "image_url" => "data:image/png;base64," <> String.duplicate("QUJD", 4_000)}]}, call(0), result(0), reasoning(0), commentary(0)]
  defp call(n), do: %{"type" => "function_call", "id" => "fc_synthetic_#{n}", "call_id" => "synthetic-call-#{n}", "name" => "synthetic_tool", "arguments" => "{}"}
  defp result(n), do: %{"type" => "function_call_output", "call_id" => "synthetic-call-#{n}", "output" => String.duplicate("synthetic output #{n}\n", 2_000)}
  defp reasoning(n), do: %{"type" => "reasoning", "id" => "rs_synthetic_#{n}", "summary" => [%{"type" => "summary_text", "text" => "synthetic summary"}], "encrypted_content" => String.duplicate("c#{n}", 300), "status" => "completed"}
  defp commentary(n), do: %{"type" => "message", "id" => "msg_synthetic_#{n}", "role" => "assistant", "phase" => "commentary", "content" => [%{"type" => "output_text", "text" => "synthetic commentary #{n}", "annotations" => []}]}
  defp mail(n), do: %{"type" => "agent_message", "author" => "/root/worker", "recipient" => "/root", "content" => [%{"type" => "input_text", "text" => "synthetic update #{n}"}]}
end
