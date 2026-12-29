defmodule CodexPoolerWeb.V1.ModelsControllerTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import CodexPooler.PoolerFixtures

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport,
    only: [
      auth: 2,
      gateway_setup: 1,
      gateway_setup: 2,
      prime_routing_quota!: 1,
      pricing_config: 1,
      pricing_snapshot!: 2,
      start_upstream: 1
    ]

  alias CodexPooler.Accounting.Request
  alias CodexPooler.AccountingBoundaryTrace
  alias CodexPooler.Catalog.{OpenAIPricingImporter, PricingSnapshot}
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Pools.ModelServingOverride
  alias CodexPooler.Repo

  test "GET /v1/models returns an OpenAI-compatible list without upstream dispatch", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    conn = conn |> auth(setup) |> get("/v1/models")

    assert %{"object" => "list", "data" => [model], "first_id" => first_id, "last_id" => last_id, "has_more" => false} = json_response(conn, 200)
    assert first_id == model["id"] and last_id == first_id
    assert model["id"] == setup.model.exposed_model_id
    assert model["object"] == "model"
    assert model["owned_by"] == "codex-pooler"
    assert model["permission"] == []
    assert model["display_name"] == setup.model.display_name
    assert model["supports_streaming"] == true
    assert model["supports_tools"] == true
    assert model["supports_reasoning"] == true
    assert model["input_modalities"] == ["text"]
    assert is_integer(model["created"])
    refute Map.has_key?(model, "metadata")
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/v1/models"
    assert request.transport == "http_json"
    assert request.status == "succeeded"
    assert request.request_metadata["operation"] == "models"
    assert request.request_metadata["model_source"]["upstream_identity_id"] == setup.identity.id
  end

  test "GET /v1/models pages the current visible catalog in both directions with stable timestamp ties", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{}))
    setup = gateway_setup(upstream)
    setup.model |> Ecto.Changeset.change(first_seen_at: ~U[2025-01-01 00:00:00.000000Z]) |> Repo.update!()
    original = setup.model.exposed_model_id

    for {id, created} <- [
          {"model-b", ~U[2025-01-02 00:00:00.000001Z]},
          {"model-az-hidden", ~U[2025-01-02 00:00:00.000003Z]},
          {"model-a", ~U[2025-01-02 00:00:00.000002Z]}
        ] do
      model_fixture(setup.pool, %{
        exposed_model_id: id,
        metadata: %{"source_assignment_ids" => [setup.assignment.id], "source_assignment_models" => %{setup.assignment.id => %{"slug" => id}}}
      })
      |> Ecto.Changeset.change(first_seen_at: created)
      |> Repo.update!()
    end

    visible = [original, "model-a", "model-b"]
    key = setup.api_key |> Ecto.Changeset.change(allowed_model_identifiers: visible) |> Repo.update!()
    page = fn params -> conn |> recycle() |> auth(setup) |> get("/v1/models", params) |> json_response(200) end

    assert %{"first_id" => "model-b", "last_id" => ^original, "has_more" => false, "data" => all} = page.(%{})
    assert Enum.map(all, & &1["id"]) == Enum.reverse(visible)
    assert page.(%{"limit" => "10000", "order" => "desc"}) == page.(%{})

    for {order, [first, second, third]} <- [{"asc", visible}, {"desc", Enum.reverse(visible)}] do
      params = %{"order" => order, "limit" => "1"}
      assert %{"data" => [%{"id" => ^first}], "first_id" => ^first, "last_id" => ^first, "has_more" => true} = page.(params)
      assert %{"data" => [%{"id" => ^second}], "first_id" => ^second, "last_id" => ^second, "has_more" => true} = page.(Map.put(params, "after", first))
      assert %{"data" => [%{"id" => ^third}], "first_id" => ^third, "last_id" => ^third, "has_more" => false} = page.(Map.put(params, "after", second))
      assert %{"data" => [], "first_id" => nil, "last_id" => nil, "has_more" => false} = page.(Map.put(params, "after", third))
      assert %{"data" => [_, _], "first_id" => ^first, "last_id" => ^second, "has_more" => true} = page.(%{params | "limit" => "2"})
    end

    key |> Ecto.Changeset.change(allowed_model_identifiers: [original]) |> Repo.update!()

    for cursor <- ["model-a", "model-az-hidden", "model-unknown"] do
      response = conn |> recycle() |> auth(setup) |> get("/v1/models", %{"after" => cursor})
      assert %{"error" => %{"code" => "invalid_request", "param" => "after"}} = json_response(response, 400)
      refute response.resp_body =~ cursor
    end

    assert %{"data" => [%{"id" => ^original}], "has_more" => false} = page.(%{})
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(from(r in Request, where: r.pool_id == ^setup.pool.id and r.status == "succeeded"), :count) == 14
  end

  test "GET /v1/models returns a terminal empty page when the key sees no models", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{}))
    setup = gateway_setup(upstream)
    setup.api_key |> Ecto.Changeset.change(allowed_model_identifiers: ["unavailable-model"]) |> Repo.update!()
    response = conn |> auth(setup) |> get("/v1/models?limit=1")

    assert %{"object" => "list", "data" => [], "first_id" => nil, "last_id" => nil, "has_more" => false} = json_response(response, 200)
    assert FakeUpstream.count(upstream) == 0
  end

  test "GET /v1/models authenticates before validating pagination and rejects malformed query values", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{}))
    setup = gateway_setup(upstream)
    assert get(conn, "/v1/models?limit=0").status == 401

    for {param, values} <- [{"limit", ["0", "-1", "1.5", "10001", "2x", "", String.duplicate("9", 100), ["1"]]}, {"order", ["", "ASC", "newest", ["asc"]]}, {"after", ["", ["model"]]}],
        value <- values do
      response = conn |> recycle() |> auth(setup) |> get("/v1/models", %{param => value})
      assert %{"error" => %{"code" => "invalid_request", "param" => ^param}} = json_response(response, 400)
    end

    assert FakeUpstream.count(upstream) == 0
    refute Repo.exists?(from(r in Request, where: r.pool_id == ^setup.pool.id and r.status == "succeeded"))
  end

  test "GET /v1/models omits the raw idempotency key at the accounting boundary", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)
    raw_key = "models-private-key-#{System.unique_integer([:positive])}"

    {conn, [_auth, attrs]} =
      AccountingBoundaryTrace.capture_call(
        {CodexPooler.Accounting, :record_metadata_request, 2},
        fn ->
          conn
          |> auth(setup)
          |> put_req_header("idempotency-key", raw_key)
          |> get("/v1/models")
        end
      )

    assert %{"object" => "list"} = json_response(conn, 200)
    refute Map.has_key?(attrs, :idempotency_key)
    refute inspect(attrs, limit: :infinity, printable_limit: :infinity) =~ raw_key
  end

  test "GET /v1/models keeps its schema unchanged for reasoning-restricted API keys", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_reasoning_levels" => ~w(low medium high),
          "default_reasoning_level" => "high"
        }
      )

    setup.api_key
    |> Ecto.Changeset.change(enforced_reasoning_effort: "medium")
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/v1/models")

    assert %{"object" => "list", "data" => [model]} = json_response(conn, 200)
    assert model["id"] == setup.model.exposed_model_id
    refute Map.has_key?(model, "supported_reasoning_levels")
    refute Map.has_key?(model, "default_reasoning_level")
  end

  @tag :model_serving_modes
  test "GET /v1/models is unchanged while the Pool model mode switches", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    baseline = conn |> auth(setup) |> get("/v1/models")

    assert %{"object" => "list", "data" => [%{"id" => exposed_model_id} = baseline_model]} =
             json_response(baseline, 200)

    for mode <- ["full", "lite"] do
      put_models_model_serving_mode!(setup, mode)
      response = conn |> recycle() |> auth(setup) |> get("/v1/models")

      assert %{"object" => "list", "data" => [model]} = json_response(response, 200)
      assert model == baseline_model
      assert model["id"] == exposed_model_id
      refute Map.has_key?(model, "use_responses_lite")
      refute model["id"] =~ "-lite"
      refute model["id"] =~ "-full"
    end

    assert FakeUpstream.count(upstream) == 0
  end

  test "GET /v1/models only exposes policy-authorized visible models", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    %{assignment: allowed_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Allowed visible upstream"
      })

    allowed_visible =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-visible-allowed",
        upstream_model_id: "provider-gpt-visible-allowed",
        display_name: "Visible Allowed",
        metadata: %{
          "source_assignment_ids" => [allowed_assignment.id],
          "source_assignment_models" => %{
            allowed_assignment.id => %{
              "slug" => "gpt-visible-allowed",
              "input_modalities" => ["text"]
            }
          }
        }
      })

    %{assignment: hidden_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Policy hidden upstream"
      })

    _hidden_by_policy =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-policy-hidden",
        upstream_model_id: "provider-gpt-policy-hidden",
        display_name: "Policy Hidden",
        metadata: %{"source_assignment_ids" => [hidden_assignment.id]}
      })

    %{assignment: unroutable_assignment} =
      upstream_assignment_fixture(setup.pool, %{
        account_label: "Unroutable upstream",
        health_status: "errored"
      })

    _unroutable =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-unroutable",
        upstream_model_id: "provider-gpt-unroutable",
        display_name: "Unroutable",
        metadata: %{"source_assignment_ids" => [unroutable_assignment.id]}
      })

    _suppressed =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-suppressed",
        upstream_model_id: "provider-gpt-suppressed",
        display_name: "Suppressed",
        status: "suppressed",
        metadata: %{"source_assignment_ids" => [setup.assignment.id]}
      })

    setup.api_key
    |> Ecto.Changeset.change(%{
      allowed_model_identifiers: [
        setup.model.exposed_model_id,
        allowed_visible.exposed_model_id,
        "gpt-unroutable",
        "gpt-suppressed"
      ]
    })
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/v1/models")

    assert %{"object" => "list", "data" => data} = json_response(conn, 200)

    assert Enum.map(data, & &1["id"]) == [
             allowed_visible.exposed_model_id,
             setup.model.exposed_model_id
           ]

    refute Enum.any?(data, &(&1["id"] == "gpt-policy-hidden"))
    refute Enum.any?(data, &(&1["id"] == "gpt-unroutable"))
    refute Enum.any?(data, &(&1["id"] == "gpt-suppressed"))
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/v1/models"
    assert request.request_metadata["operation"] == "models"
  end

  test "GET /v1/models exposes SDK-readable context length without backend metadata", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 272_000,
            "max_context_window" => 272_000,
            "auto_compact_token_limit" => nil,
            "comp_hash" => "comp-fixture-hash"
          }
        }
      )

    conn = conn |> auth(setup) |> get("/v1/models")

    assert %{"object" => "list", "data" => [model]} = json_response(conn, 200)
    assert model["id"] == setup.model.exposed_model_id
    assert model["object"] == "model"
    assert model["owned_by"] == "codex-pooler"
    assert model["permission"] == []
    assert model["display_name"] == setup.model.display_name
    assert model["supports_streaming"] == true
    assert model["supports_tools"] == true
    assert model["supports_reasoning"] == true
    assert model["input_modalities"] == ["text"]
    assert is_integer(model["created"])
    assert model["context_length"] == 258_400

    refute Map.has_key?(model, "upstream_model_id")
    refute Map.has_key?(model, "source_assignment_ids")
    refute Map.has_key?(model, "status")
    refute Map.has_key?(model, "supported_in_api")
    refute Map.has_key?(model, "pricing")
    refute Map.has_key?(model, "quotas")
    refute Map.has_key?(model, "account_label")
    refute Map.has_key?(model, "routing_state")
    refute Map.has_key?(model, "secret")
    refute Map.has_key?(model, "input_context_window")
    refute Map.has_key?(model, "metadata")
    refute Map.has_key?(model, "max_context_window")
    refute Map.has_key?(model, "auto_compact_token_limit")
    refute Map.has_key?(model, "comp_hash")
  end

  test "GET /v1/models resolves context from the selected native maximum when context is absent",
       %{
         conn: conn
       } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "max_context_window" => 200_000,
            "effective_context_window_percent" => 90
          }
        }
      )

    backend_conn = conn |> auth(setup) |> get("/backend-api/codex/models")
    assert %{"models" => [native_model]} = json_response(backend_conn, 200)
    assert native_model["context_window"] == nil
    assert native_model["max_context_window"] == 200_000

    public_conn = conn |> auth(setup) |> get("/v1/models")
    assert %{"data" => [public_model]} = json_response(public_conn, 200)
    assert public_model["context_length"] == 180_000
    refute Map.has_key?(public_model, "max_context_window")
    assert FakeUpstream.count(upstream) == 0
  end

  test "catalogs preserve the native client schema across Full and Lite serving modes", %{
    conn: conn
  } do
    # The released Codex client uses this ModelsResponse/ModelInfo wire schema.
    source = %{
      "slug" => "gpt-test-model",
      "display_name" => "Sample model",
      "supported_reasoning_levels" => [%{"effort" => "medium", "description" => ""}],
      "default_reasoning_level" => "medium",
      "shell_type" => "unified_exec",
      "visibility" => "list",
      "supported_in_api" => true,
      "priority" => 0,
      "support_verbosity" => false,
      "truncation_policy" => %{"mode" => "tokens", "limit" => 10_000},
      "experimental_supported_tools" => [],
      "model_messages" => %{"instructions_template" => ""},
      "context_window" => 200_000,
      "max_context_window" => 300_000,
      "effective_context_window_percent" => 90,
      "input_modalities" => ["text", "image"],
      "supports_image_detail_original" => true,
      "supports_reasoning_summary_parameter" => false,
      "service_tiers" => [],
      "use_responses_lite" => true
    }

    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream, model_metadata: %{"upstream_model" => source})

    for mode <- ["full", "lite"] do
      put_models_model_serving_mode!(setup, mode)
      native_conn = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
      assert %{"models" => [native]} = json_response(native_conn, 200)

      expected = Map.put(source, "use_responses_lite", mode == "lite")
      assert Map.take(native, Map.keys(source)) == expected

      public_conn = conn |> recycle() |> auth(setup) |> get("/v1/models")
      assert %{"data" => [public]} = json_response(public_conn, 200)
      assert public["id"] == source["slug"]
      assert public["context_length"] == 180_000
      assert public["input_modalities"] == ["text", "image"]
      refute Map.has_key?(public, "model_messages")
      refute Map.has_key?(public, "use_responses_lite")
    end

    assert FakeUpstream.count(upstream) == 0
  end

  test "GET /v1/models preserves the default effective window when long-context pricing exists", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 272_000,
            "max_context_window" => 872_000,
            "effective_context_window_percent" => 95,
            "auto_compact_token_limit" => nil
          }
        }
      )

    pricing_snapshot!(setup.model, %{config: pricing_config(%{"price_bucket" => "long_context"})})

    conn = conn |> auth(setup) |> get("/v1/models")

    assert %{"object" => "list", "data" => [model]} = json_response(conn, 200)
    assert model["context_length"] == 258_400
    refute Map.has_key?(model, "max_context_window")
    refute Map.has_key?(model, "auto_compact_token_limit")
    assert FakeUpstream.count(upstream) == 0
  end

  test "pricing changes preserve both catalogs and the native ETag in Full and Lite", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 300_000,
            "max_context_window" => 900_000,
            "auto_compact_token_limit" => 180_000,
            "effective_context_window_percent" => 90
          }
        }
      )

    for mode <- ["full", "lite"] do
      put_models_model_serving_mode!(setup, mode)
      before = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
      before_body = json_response(before, 200)
      etag = get_resp_header(before, "etag")
      assert [_] = etag

      for bucket <- ["short_context", "long_context"] do
        pricing_snapshot!(setup.model, %{config: pricing_config(%{"price_bucket" => bucket})})
        after_price_change = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
        assert json_response(after_price_change, 200) == before_body
        assert get_resp_header(after_price_change, "etag") == etag
        assert %{"models" => [native]} = before_body
        assert native["context_window"] == 300_000
        assert native["max_context_window"] == 900_000
        assert native["auto_compact_token_limit"] == 180_000
        assert native["use_responses_lite"] == (mode == "lite")

        public = conn |> recycle() |> auth(setup) |> get("/v1/models") |> json_response(200)
        assert %{"data" => [%{"context_length" => 270_000}]} = public
      end
    end

    assert FakeUpstream.count(upstream) == 0
  end

  test "imported billing cutoffs and account context cohorts change independently in Full and Lite", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        exposed_model_id: "gpt-example-context",
        pricing_ref: "openai/gpt-example-context",
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 200_000,
            "max_context_window" => 300_000,
            "auto_compact_token_limit" => 150_000,
            "effective_context_window_percent" => 90
          }
        }
      )

    siblings =
      for label <- ["Sample cohort A", "Sample cohort B"] do
        sibling = active_upstream_assignment_fixture(setup.pool, %{account_label: label})
        prime_routing_quota!(sibling.identity)
        sibling.assignment
      end

    singleton = setup.model.metadata["source_assignment_models"][setup.assignment.id]

    majority =
      Map.merge(singleton, %{
        "context_window" => 300_000,
        "max_context_window" => 900_000,
        "auto_compact_token_limit" => 180_000
      })

    updated_majority =
      Map.merge(majority, %{
        "context_window" => 450_000,
        "max_context_window" => 1_000_000,
        "auto_compact_token_limit" => 420_000
      })

    for {mode, day} <- [{"full", 1}, {"lite", 3}] do
      put_models_model_serving_mode!(setup, mode)
      put_context_cohorts!(setup, siblings, singleton, majority)
      import_context_prices!(setup.model, day, 272_000, 2)
      before_prices = context_catalogs(conn, setup)
      assert_context_catalogs(before_prices, mode, 300_000, 900_000, 180_000)

      import_context_prices!(setup.model, day + 1, 500_000, 7)
      after_prices = context_catalogs(conn, setup)
      assert after_prices.etag == before_prices.etag
      assert after_prices == before_prices

      snapshots = context_price_snapshots(setup.model)
      newest = Enum.filter(snapshots, &(&1.config["context_pricing"]["long_context_input_tokens_gt"] == 500_000))
      assert Enum.any?(newest, &Decimal.equal?(&1.input_token_micros, Decimal.new(7)))
      assert Enum.any?(snapshots, &(&1.config["context_pricing"]["long_context_input_tokens_gt"] == 272_000))

      put_context_cohorts!(setup, siblings, singleton, updated_majority)
      after_context = context_catalogs(conn, setup)
      assert_context_catalogs(after_context, mode, 450_000, 1_000_000, 420_000)
      refute after_context.etag == after_prices.etag
      assert context_price_snapshots(setup.model) == snapshots
    end

    assert FakeUpstream.count(upstream) == 0
  end

  test "GET /v1/models uses the same canonical context source as native Codex", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        exposed_model_id: "gpt-6.1-sol",
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 272_000,
            "max_context_window" => 272_000,
            "auto_compact_token_limit" => nil
          }
        }
      )

    %{assignment: long_assignment_a, identity: long_identity_a} =
      active_upstream_assignment_fixture(setup.pool, %{account_label: "Long context A"})

    %{assignment: long_assignment_b, identity: long_identity_b} =
      active_upstream_assignment_fixture(setup.pool, %{account_label: "Long context B"})

    prime_routing_quota!(long_identity_a)
    prime_routing_quota!(long_identity_b)

    short_source = setup.model.metadata["source_assignment_models"][setup.assignment.id]

    long_source =
      short_source
      |> Map.put("max_context_window", 872_000)

    setup.model
    |> Ecto.Changeset.change(%{
      source_assignment_count: 3,
      metadata:
        setup.model.metadata
        |> Map.put("upstream_model", short_source)
        |> Map.put("source_assignment_ids", [
          setup.assignment.id,
          long_assignment_a.id,
          long_assignment_b.id
        ])
        |> Map.put("source_assignment_models", %{
          setup.assignment.id => short_source,
          long_assignment_a.id => long_source,
          long_assignment_b.id => long_source
        })
    })
    |> Repo.update!()

    pricing_snapshot!(setup.model, %{config: pricing_config(%{"price_bucket" => "long_context"})})

    backend_conn = conn |> auth(setup) |> get("/backend-api/codex/models")
    public_conn = conn |> recycle() |> auth(setup) |> get("/v1/models")

    assert %{"models" => [backend_model]} = json_response(backend_conn, 200)
    assert %{"object" => "list", "data" => [public_model]} = json_response(public_conn, 200)

    assert backend_model["slug"] == "gpt-6.1-sol"
    assert backend_model["context_window"] == 272_000
    assert backend_model["max_context_window"] == 872_000
    assert backend_model["effective_context_window_percent"] == 95
    assert public_model["context_length"] == 258_400
    assert FakeUpstream.count(upstream) == 0
  end

  test "GET /v1/models flattens the native Codex context percentage exactly once", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 272_000,
            "max_context_window" => 272_000,
            "effective_context_window_percent" => 95,
            "auto_compact_token_limit" => nil
          }
        }
      )

    backend_conn = conn |> auth(setup) |> get("/backend-api/codex/models")
    public_conn = conn |> recycle() |> auth(setup) |> get("/v1/models")

    assert %{"models" => [backend_model]} = json_response(backend_conn, 200)
    assert %{"object" => "list", "data" => [public_model]} = json_response(public_conn, 200)

    assert backend_model["context_window"] == 272_000
    assert backend_model["max_context_window"] == 272_000
    assert is_nil(backend_model["auto_compact_token_limit"])
    assert backend_model["effective_context_window_percent"] == 95
    assert public_model["context_length"] == 258_400

    assert public_model["context_length"] ==
             div(
               backend_model["context_window"] *
                 backend_model["effective_context_window_percent"],
               100
             )

    assert FakeUpstream.count(upstream) == 0
  end

  defp put_context_cohorts!(setup, siblings, singleton, majority) do
    sources = Map.new(siblings, &{&1.id, majority}) |> Map.put(setup.assignment.id, singleton)

    setup.model
    |> Ecto.Changeset.change(
      source_assignment_count: map_size(sources),
      metadata:
        setup.model.metadata
        |> Map.put("source_assignment_ids", Map.keys(sources))
        |> Map.put("source_assignment_models", sources)
    )
    |> Repo.update!()
  end

  defp import_context_prices!(model, day, cutoff, input_rate) do
    payload = %{
      "schema_version" => 2,
      "generated_at" => "2026-10-#{day |> Integer.to_string() |> String.pad_leading(2, "0")}T00:00:00Z",
      "source" => "synthetic",
      "source_url" => "https://example.com/pricing",
      "models_count" => 1,
      "tools_count" => 1,
      "tools" => %{
        "sample-tool" => %{"details" => "Synthetic tool", "price" => 0, "pricing" => "$0", "tool" => "Sample Tool"}
      },
      "models" => %{
        model.exposed_model_id => %{
          "model" => model.exposed_model_id,
          "category" => "language_model",
          "categories" => ["language_model"],
          "pricing_type" => "per_1m_tokens",
          "pricing_types" => ["per_1m_tokens"],
          "prices" => %{
            "standard" => %{
              "default" => %{"input" => input_rate, "output" => 10},
              "long_context" => %{"input" => input_rate * 2, "output" => 20}
            }
          },
          "context_pricing" => %{
            "version" => 1,
            "tiers" => %{
              "standard" => %{
                "status" => "known",
                "long_context_input_tokens_gt" => cutoff,
                "provenance" => %{"locator" => "example/standard", "evidence_sha256" => String.duplicate("a", 64)}
              }
            }
          }
        }
      }
    }

    path = Path.join(System.tmp_dir!(), "context-pricing-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, CodexPooler.JSON.encode!(payload))
    assert {:ok, %{inserted: 2}} = OpenAIPricingImporter.import_file(path)
    File.rm!(path)
    refute File.exists?(path)
  end

  defp context_price_snapshots(model) do
    Repo.all(from snapshot in PricingSnapshot, where: snapshot.model_identifier == ^model.exposed_model_id, order_by: snapshot.id)
  end

  defp context_catalogs(conn, setup) do
    handler_id = {__MODULE__, System.unique_integer([:positive])}
    parent = self()
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == parent and metadata[:repo] == Repo do
            send(parent, {handler_id, String.contains?(metadata.query, "pricing_snapshots")})
          end
        end,
        nil
      )

    try do
      native = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
      public = conn |> recycle() |> auth(setup) |> get("/v1/models")
      assert_received {^handler_id, false}
      refute_received {^handler_id, true}
      assert [_] = get_resp_header(native, "etag")
      %{native: json_response(native, 200), public: json_response(public, 200), etag: get_resp_header(native, "etag")}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp assert_context_catalogs(catalogs, mode, context, maximum, compaction) do
    assert %{"models" => [native]} = catalogs.native
    assert native["context_window"] == context
    assert native["max_context_window"] == maximum
    assert native["auto_compact_token_limit"] == compaction
    assert native["effective_context_window_percent"] == 90
    assert native["use_responses_lite"] == (mode == "lite")
    assert %{"data" => [public]} = catalogs.public
    assert public["context_length"] == div(context * 90, 100)
    refute Map.has_key?(public, "auto_compact_token_limit")
    refute Map.has_key?(public, "use_responses_lite")
  end

  defp put_models_model_serving_mode!(setup, mode) do
    timestamp = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    case Repo.get_by(ModelServingOverride,
           pool_id: setup.pool.id,
           exposed_model_id: setup.model.exposed_model_id
         ) do
      nil ->
        Repo.insert!(%ModelServingOverride{
          pool_id: setup.pool.id,
          exposed_model_id: setup.model.exposed_model_id,
          mode: mode,
          created_at: timestamp,
          updated_at: timestamp
        })

      override ->
        override
        |> Ecto.Changeset.change(mode: mode, updated_at: timestamp)
        |> Repo.update!()
    end
  end
end
