defmodule CodexPooler.Gateway.Metadata.CodexModelDecodeContractTest do
  # The released Codex client decodes the whole
  # catalog as one `ModelsResponse`, so one entry it cannot decode discards
  # every entry. Every body the catalog builders serve must satisfy the
  # client's `ModelInfo` decode, and for a client inside the verified window an
  # entry that does not is left out instead of served. The vectors' verdicts
  # are checked against released decoders (`codex debug
  # models` with `model_catalog_json`, the same serde path as the network
  # fetch): every vector the contract rejects the client rejects, and every
  # tolerated vector and served body the client decodes.
  use ExUnit.Case, async: true

  alias CodexPooler.Catalog.Model
  alias CodexPooler.CodexCatalogShapes
  alias CodexPooler.Gateway.Metadata.CodexCatalog
  alias CodexPooler.Gateway.Metadata.CodexModelDecodeContract

  describe "every served projection" do
    test "is decodable after the JSON round trip the client receives" do
      bodies = CodexCatalogShapes.served_bodies()

      assert length(bodies) == 24

      for {label, _representation, body} <- bodies do
        wire = body |> Jason.encode!() |> Jason.decode!()

        assert [_ | _] = wire["models"], label

        for entry <- wire["models"] do
          assert CodexModelDecodeContract.violations(entry) == [], "#{label} #{entry["slug"]}"
        end
      end
    end

    test "loses nothing under the decode check when every entry decodes" do
      by_label = Map.new(CodexCatalogShapes.served_bodies(), fn {label, _representation, body} -> {label, body} end)

      checked = Enum.filter(Map.keys(by_label), &String.ends_with?(&1, "/decode_checked"))
      assert length(checked) == 8

      for label <- checked do
        template_label = String.replace_suffix(label, "/decode_checked", "/instructions_template")
        assert Map.fetch!(by_label, label) == Map.fetch!(by_label, template_label), label
      end
    end
  end

  describe "violations/1" do
    test "the shared decoder preserves cost and history notes fields first read by 0.180" do
      slug = "sample-cost-budget"
      source = CodexCatalogShapes.synced_source(slug)
      budget = %{"initial_budget" => 2.5, "cost_per_second" => 1, "cost_per_prefill_token" => 0.01, "cost_per_decode_token" => 0.5}

      # Earlier decoders ignore these fields. A malformed new value alone
      # must not hide an otherwise decodable model from those clients.
      for {cost, tools, version} <- [{budget, true, "harness_v1"}, {nil, false, nil}, {%{}, true, nil}, {budget, nil, nil}, {budget, false, 1}] do
        token_budget = %{
          "enabled" => true,
          "reminder_threshold_tokens" => 4,
          "reminder_message_template" => "Reminder",
          "guidance_message" => "Guidance",
          "auto_compact_fallback_prompt" => "Compact",
          "auto_compact_fallback_buffer_tokens" => 1,
          "history_notes_tools_in_code_mode" => tools,
          "history_notes_api_version" => version
        }

        entry = source |> put_in(["model_messages", "persistent_cost_budget"], cost) |> put_in(["model_messages", "token_budget"], token_budget)
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"model_messages" => %{"persistent_cost_budget" => ^cost, "token_budget" => ^token_budget}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves skill, environment and async compaction fields introduced in 0.179" do
      slug = "sample-async-compaction"
      source = CodexCatalogShapes.synced_source(slug)
      messages = %{"before_suffix" => "Before", "after_suffix" => "After"}

      for {defer, short, environment, framing} <- [{true, false, true, messages}, {nil, true, false, nil}, {false, nil, nil, %{"before_suffix" => 1}}, {"unknown", 1, "true", false}] do
        entry = source |> Map.merge(%{"defer_skill_tools" => defer, "short_skill_tool_descriptions" => short, "defer_environment_context" => environment}) |> put_in(["model_messages", "async_compaction"], framing)
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"defer_skill_tools" => ^defer, "short_skill_tool_descriptions" => ^short, "defer_environment_context" => ^environment, "model_messages" => %{"async_compaction" => ^framing}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves skill layout and deferred tool headers first decoded by 0.178" do
      slug = "sample-skill-catalog"
      source = CodexCatalogShapes.synced_source(slug)

      for {layout, pathless, exec, search} <- [{"descriptions_and_names", true, "", "Search"}, {"legacy", false, "Exec", ""}, {nil, nil, nil, nil}, {"unknown", "yes", false, 7}] do
        headers = %{"deferred_tools_exec_header" => exec, "deferred_tools_search_header" => search}
        entry = source |> Map.put("skill_catalog_layout", layout) |> Map.put("pathless_host_skills", pathless) |> put_in(["model_messages", "tools"], %{"incremental_tools" => headers})
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"skill_catalog_layout" => ^layout, "pathless_host_skills" => ^pathless, "model_messages" => %{"tools" => %{"incremental_tools" => ^headers}}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves the persistent turn budget first decoded by 0.177" do
      slug = "sample-persistent-model"
      source = CodexCatalogShapes.synced_source(slug)
      budget = %{"instructions" => "Synthetic instructions", "deadline_template" => "Finish by {{ deadline }}", "budget_seconds" => 60, "refresh_interval_seconds" => 0}

      for value <- [nil, budget, %{budget | "budget_seconds" => -1}, Map.delete(budget, "deadline_template")] do
        entry = put_in(source, ["model_messages", "persistent_turn_budget"], value)
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"model_messages" => %{"persistent_turn_budget" => ^value}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves optional metadata first interpreted by 0.176" do
      slug = "sample-catalog-options"
      source = CodexCatalogShapes.synced_source(slug)

      for {deferred, compress, threshold} <- [{true, false, 500}, {nil, nil, nil}, {nil, "unknown", -1}] do
        entry = source |> Map.put("deferred_message_user_tools", deferred) |> Map.put("compress_skill_paths", compress) |> put_in(["model_messages", "auto_review"], %{"deny_threshold_basis_points" => threshold})
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"deferred_message_user_tools" => ^deferred, "compress_skill_paths" => ^compress, "model_messages" => %{"auto_review" => %{"deny_threshold_basis_points" => ^threshold}}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves code mode and async tool metadata introduced in 0.175" do
      slug = "sample-async-tool-model"
      source = CodexCatalogShapes.synced_source(slug)

      for {flag, message} <- [{true, %{"description" => "Synthetic message"}}, {"unrecognized", %{"description" => 7}}, {false, nil}] do
        entry = source |> Map.put("code_mode_all_tools_schema", flag) |> put_in(["model_messages", "tools"], %{"send_message_to_user_async" => message})
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"code_mode_all_tools_schema" => ^flag, "model_messages" => %{"tools" => %{"send_message_to_user_async" => ^message}}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves optional collaboration guidance and stop-agent metadata" do
      slug = "sample-collaboration-model"
      source = CodexCatalogShapes.synced_source(slug)

      for {initial, stop} <- [{"Synthetic guidance", %{"description" => "Synthetic description"}}, {false, %{"description" => 7}}, {nil, nil}] do
        entry = source |> put_in(["model_messages", "collaboration_modes", "initial"], initial) |> put_in(["model_messages", "tools"], %{"multi_agent" => %{"stop_agent" => stop}})
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"model_messages" => %{"collaboration_modes" => %{"initial" => ^initial}, "tools" => %{"multi_agent" => %{"stop_agent" => ^stop}}}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves search and tool settings interpreted differently by 0.172 and 0.173" do
      slug = "sample-tool-settings"
      source = CodexCatalogShapes.synced_source(slug)

      for {provider, budget, namespaces} <- [{"future_provider", 512, %{"functions" => "Synthetic guidance"}}, {"standalone", -1, %{"functions" => 7}}] do
        tools = %{"description_prefix_budget_bytes" => budget, "indirect_description_prefixes" => %{"builtin_tool_namespaces" => namespaces}}
        entry = source |> Map.put("web_search_provider", provider) |> put_in(["model_messages", "tools"], tools)
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"web_search_provider" => ^provider, "model_messages" => %{"tools" => ^tools}}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves provider access-program availability across decoder versions" do
      slug = "sample-availability-model"
      source = CodexCatalogShapes.synced_source(slug)
      programs = %{"cyber" => []}

      # Older clients ignore the nested field. The common contract leaves its
      # value intact even when only a newer decoder would reject its type.
      for availability <- [%{}, %{"daybreak_availability" => "enrollment_required"}, %{"daybreak_availability" => "future_status"}, %{"daybreak_availability" => nil}] do
        metadata = Map.merge(programs, availability)
        entry = Map.put(source, "available_access_programs", metadata)
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"available_access_programs" => ^metadata}] = catalog.body["models"]
      end
    end

    test "the checked catalog preserves the multi-agent code mode flag across decoder versions" do
      slug = "sample-code-mode-model"
      source = CodexCatalogShapes.synced_source(slug)

      for flag <- [nil, true, false, "unrecognized"] do
        entry = Map.put(source, "multi_agent_tools_in_code_mode", flag)
        assert {:ok, catalog} = build([{model(slug), entry}], :decode_checked)
        assert [%{"multi_agent_tools_in_code_mode" => ^flag}] = catalog.body["models"]
      end
    end

    test "the common decoder ignores current-only guidance while preserving its value" do
      for guidance <- [nil, "Synthetic guidance", 7, false, %{}] do
        entry = "sample-guidance-model" |> CodexCatalogShapes.synced_source() |> put_in(["model_messages", "content_filter_guidance"], guidance)
        assert CodexModelDecodeContract.violations(entry) == []
        assert {:ok, catalog} = build([{model("sample-guidance-model"), entry}], :decode_checked)
        assert [served] = catalog.body["models"]
        assert served["model_messages"]["content_filter_guidance"] == guidance
      end
    end

    test "the common decoder preserves permission prefixes added inside its window" do
      for prefixes <- [nil, "Synthetic {{ approved_prefixes }}", 7, false, %{}] do
        entry = "sample-permissions-model" |> CodexCatalogShapes.synced_source() |> put_in(["model_messages", "permissions"], %{"approved_prefixes" => prefixes})
        assert CodexModelDecodeContract.violations(entry) == []
        assert {:ok, catalog} = build([{model("sample-permissions-model"), entry}], :decode_checked)
        assert [served] = catalog.body["models"]
        assert served["model_messages"]["permissions"]["approved_prefixes"] == prefixes
      end
    end

    test "diagnostics distinguish unknown enum variants from malformed values without retaining content" do
      base = CodexCatalogShapes.synced_source("sample-diagnostic-model")
      assert CodexModelDecodeContract.violation_classes(Map.put(base, "shell_type", "new_provider_variant")) == ["new_enum_variant"]
      assert CodexModelDecodeContract.violation_classes(Map.put(base, "shell_type", 17)) == ["malformed_entry"]
      assert CodexModelDecodeContract.violation_classes(base |> Map.put("shell_type", "new_provider_variant") |> Map.delete("priority")) == ["malformed_entry", "new_enum_variant"]
      assert CodexModelDecodeContract.violation_classes(Map.put(base, "input_modalities", ["text", "future_modality"])) == ["new_enum_variant"]
    end

    test "names exactly the fields the client fails to decode, before and after the JSON round trip" do
      vectors = CodexCatalogShapes.decode_vectors()
      assert Enum.count(vectors, fn {_label, _entry, expected} -> expected != [] end) == 42

      for {label, entry, expected} <- vectors do
        assert CodexModelDecodeContract.violations(entry) == expected, label
        assert entry |> Jason.encode!() |> Jason.decode!() |> CodexModelDecodeContract.violations() == expected, label
      end
    end

    test "does not judge the fields outside the window's common contract" do
      for {label, entry} <- CodexCatalogShapes.blind_vectors() do
        assert CodexModelDecodeContract.violations(entry) == [], label
      end
    end

    test "rejects an entry that is not an object" do
      for entry <- [nil, "gpt-vector", ["gpt-vector"], 7] do
        assert CodexModelDecodeContract.violations(entry) == ["<entry>"]
      end
    end

    test "the managed client release stays inside the independently verified window" do
      samples = CodexCatalogShapes.version_samples()
      current = Version.parse!(samples.current)
      assert CodexModelDecodeContract.verified_version?({current.major, current.minor, current.patch}), "qualify the managed Codex release's decoder before extending the verified window"
    end

    test "accepts both verified boundaries and refuses versions outside them" do
      samples = CodexCatalogShapes.version_samples()

      for version <- [samples.since, samples.through] do
        parsed = Version.parse!(version)
        assert CodexModelDecodeContract.verified_version?({parsed.major, parsed.minor, parsed.patch}), version
      end

      for version <- [samples.before, samples.after, "1.0.0"] do
        parsed = Version.parse!(version)
        refute CodexModelDecodeContract.verified_version?({parsed.major, parsed.minor, parsed.patch}), version
      end
    end
  end

  describe "the served catalog" do
    test "leaves out only the entry its client cannot decode, and only under the decode check" do
      sources = [
        {model("gpt-decodable"), CodexCatalogShapes.synced_source("gpt-decodable")},
        {model("gpt-undecodable"), Map.delete(CodexCatalogShapes.synced_source("gpt-undecodable"), "priority")},
        {model("gpt-legacy"), CodexCatalogShapes.legacy_source("gpt-legacy")}
      ]

      assert {:ok, checked} = build(sources, :decode_checked)
      assert Enum.map(checked.body["models"], & &1["slug"]) == ["gpt-decodable", "gpt-legacy"]
      assert checked.undecodable_models == [%{slug: "gpt-undecodable", fields: ["priority"], classes: ["malformed_entry"]}]
      assert checked.etag == CodexCatalog.etag(checked.body)

      for representation <- [:instructions_template, :verbatim] do
        assert {:ok, unchecked} = build(sources, representation)
        assert Enum.map(unchecked.body["models"], & &1["slug"]) == ["gpt-decodable", "gpt-legacy", "gpt-undecodable"]
        assert unchecked.undecodable_models == []
      end

      assert {:ok, template} = build(sources, :instructions_template)
      assert checked.body["models"] == Enum.reject(template.body["models"], &(&1["slug"] == "gpt-undecodable"))
      refute checked.etag == template.etag
    end

    test "serves an empty catalog when no entry decodes" do
      sources = [{model("gpt-undecodable"), Map.delete(CodexCatalogShapes.synced_source("gpt-undecodable"), "truncation_policy")}]

      assert {:ok, checked} = build(sources, :decode_checked)
      assert checked.body == %{"models" => []}
      assert checked.undecodable_models == [%{slug: "gpt-undecodable", fields: ["truncation_policy"], classes: ["malformed_entry"]}]
    end
  end

  defp build(sources, representation) do
    policy = %{allowed_model_identifiers: nil, enforced_model_identifier: nil, enforced_reasoning_effort: nil, maximum_reasoning_effort: nil}
    CodexCatalog.build_selected_sources(sources, policy, %{}, %{}, representation)
  end

  defp model(slug) do
    %Model{
      exposed_model_id: slug,
      upstream_model_id: "provider-#{slug}",
      display_name: slug,
      status: "active",
      supports_responses: true,
      supports_streaming: true,
      supports_tools: true,
      supports_reasoning: true,
      metadata: %{}
    }
  end
end
