defmodule CodexPooler.Gateway.Payloads.StrictSchemaRepairTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Gateway.Payloads.StrictSchema

  describe "generic strict schema characterization" do
    test "generic validation retains the native non-empty type vocabulary behavior" do
      payload = %{
        "tools" => [
          strict_flat_function_tool("flat_fixture", %{"type" => "future-flat-token"}),
          strict_nested_function_tool("nested_fixture", %{"type" => "future-native-token"})
        ]
      }

      assert :ok = StrictSchema.validate(payload)
    end

    test "generic validation retains deterministic missing-type errors and ignores non-strict tools" do
      strict_payload = %{
        "tools" => [
          strict_flat_function_tool("strict_fixture", %{
            "type" => "object",
            "additionalProperties" => false,
            "properties" => %{
              "nested" => %{
                "properties" => %{},
                "required" => [],
                "additionalProperties" => false
              }
            },
            "required" => ["nested"]
          })
        ]
      }

      assert {:error,
              %{
                code: "invalid_function_parameters",
                param: "tools.0.parameters.properties.nested.type"
              }} = StrictSchema.validate(strict_payload)

      assert :ok =
               StrictSchema.validate(%{
                 "tools" => [
                   %{
                     "type" => "function",
                     "name" => "non_strict_fixture",
                     "parameters" => %{"properties" => %{}},
                     "strict" => false
                   }
                 ]
               })
    end

    test "accepts released Bash strict nullable properties without rewriting any target layout" do
      nullable = fn schema -> %{"anyOf" => [schema, %{"type" => "null"}]} end

      schema =
        strict_object_schema(%{
          "i" => %{"type" => "string"},
          "command" => %{"type" => "string"},
          "timeout" => nullable.(%{"type" => "number"}),
          "cwd" => nullable.(%{"type" => "string"}),
          "pty" => nullable.(%{"type" => "boolean"}),
          "async" => nullable.(%{"type" => "boolean"}),
          "name" => nullable.(%{"type" => "string"}),
          "ready" =>
            nullable.(
              strict_object_schema(%{
                "log" => nullable.(%{"type" => "string"}),
                "port" => nullable.(%{"type" => "number"}),
                "host" => nullable.(%{"type" => "string"}),
                "timeout" => nullable.(%{"type" => "number"})
              })
            )
        })

      Enum.each(strict_target_payloads(schema), fn {_target_label, payload, _code, _param} ->
        snapshot = payload
        assert :ok = StrictSchema.validate(payload)
        assert :ok = StrictSchema.validate_public(payload)
        assert :ok = StrictSchema.validate_public_type_vocabulary(payload)
        assert :ok = StrictSchema.validate_public_root_contract(payload)
        assert payload == snapshot
      end)
    end

    test "a nested property named parameters is not a strict target root" do
      schema = strict_object_schema(%{"parameters" => %{"anyOf" => [%{"type" => "string"}, %{"type" => "null"}]}})

      Enum.each(strict_target_payloads(schema), fn {_target_label, payload, _code, _param} ->
        assert :ok = StrictSchema.validate(payload)
        assert :ok = StrictSchema.validate_public(payload)
        assert :ok = StrictSchema.validate_public_root_contract(payload)
      end)
    end

    test "validates nested anyOf branches through arrays and existing local definitions" do
      nullable = %{"anyOf" => [%{"type" => "string"}, %{"type" => "null"}]}

      schema =
        strict_object_schema(
          %{
            "entries" => %{"type" => "array", "items" => nullable},
            "defined" => %{"$ref" => "#/$defs/value"}
          },
          %{"$defs" => %{"value" => nullable}}
        )

      payload = %{"tools" => [strict_flat_function_tool("nested_union_fixture", schema)]}
      assert :ok = StrictSchema.validate(payload)

      invalid_items = put_in(payload, ["tools", Access.at(0), "parameters", "properties", "entries", "items", "anyOf"], [%{}])

      assert {:error, %{code: "invalid_function_parameters", param: "tools.0.parameters.properties.entries.items.anyOf.0.type"}} =
               StrictSchema.validate(invalid_items)

      invalid_definition = put_in(payload, ["tools", Access.at(0), "parameters", "$defs", "value", "anyOf"], [%{}])

      assert {:error, %{code: "invalid_function_parameters", param: "tools.0.parameters.properties.defined.anyOf.0.type"}} =
               StrictSchema.validate(invalid_definition)
    end

    test "nested unions retain malformed branch and strict object refusals in every target layout" do
      invalid = [
        {%{}, ".type"},
        {%{"anyOf" => []}, ".type"},
        {%{"anyOf" => nil}, ".type"},
        {%{"anyOf" => %{}}, ".type"},
        {%{"anyOf" => [%{}]}, ".anyOf.0.type"},
        {%{"anyOf" => ["string"]}, ".anyOf.0"},
        {%{"anyOf" => [%{"type" => nil}]}, ".anyOf.0.type"},
        {%{"anyOf" => [%{"type" => "string"}, %{"type" => ""}]}, ".anyOf.1.type"},
        {%{"type" => nil, "anyOf" => [%{"type" => "string"}]}, ".type"},
        {%{"type" => [], "anyOf" => [%{"type" => "string"}]}, ".type"},
        {%{"anyOf" => [%{"type" => "object", "properties" => %{}, "required" => []}]}, ".anyOf.0"},
        {%{"anyOf" => [strict_object_schema(%{"value" => %{"type" => "string"}}, %{"required" => []})]}, ".anyOf.0.required"},
        {%{"oneOf" => [%{"type" => "string"}]}, ".type"},
        {%{"allOf" => [%{"type" => "string"}]}, ".type"}
      ]

      Enum.each(invalid, fn {candidate, suffix} ->
        schema = strict_object_schema(%{"candidate" => candidate})

        Enum.each(strict_target_payloads(schema), fn {_target_label, payload, code, root_param} ->
          param = root_param <> ".properties.candidate" <> suffix
          assert {:error, %{status: 400, code: ^code, param: ^param}} = StrictSchema.validate(payload)
        end)
      end)
    end

    test "a typeless root union remains refused by native and public strict root contracts" do
      schema = %{"anyOf" => [strict_object_schema(%{}), strict_object_schema(%{})]}

      Enum.each(strict_target_payloads(schema), fn {_target_label, payload, code, root_param} ->
        param = root_param <> ".type"
        assert {:error, %{status: 400, code: ^code, param: ^param}} = StrictSchema.validate(payload)
        assert {:error, %{status: 400, code: ^code, param: ^root_param}} = StrictSchema.validate_public_root_contract(payload)
      end)
    end
  end

  describe "validate_public_type_vocabulary/1" do
    test "accepts every public primitive and preserves unique union order" do
      schema = %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "array" => %{"type" => "array", "items" => %{"type" => "string"}},
          "boolean" => %{"type" => "boolean"},
          "integer" => %{"type" => "integer"},
          "null" => %{"type" => "null"},
          "number" => %{"type" => "number"},
          "object" => %{
            "type" => "object",
            "additionalProperties" => false,
            "properties" => %{},
            "required" => []
          },
          "string" => %{"type" => "string"},
          "union" => %{"type" => ["string", "null", "integer"]}
        },
        "required" => ~w(array boolean integer null number object string union)
      }

      payload = %{"tools" => [strict_flat_function_tool("vocabulary_fixture", schema)]}
      snapshot = payload

      assert :ok = StrictSchema.validate_public_type_vocabulary(payload)
      assert payload == snapshot

      assert get_in(payload, ["tools", Access.at(0), "parameters", "properties", "union", "type"]) ==
               ["string", "null", "integer"]
    end

    test "allows an absent type for the later repair and generic validation stages" do
      payload = %{
        "tools" => [
          strict_flat_function_tool("missing_type_fixture", %{
            "properties" => %{},
            "required" => [],
            "additionalProperties" => false
          })
        ]
      }

      assert :ok = StrictSchema.validate_public_type_vocabulary(payload)
    end

    test "rejects invalid explicit scalar and list type forms" do
      invalid_types = [
        nil,
        "",
        "future-type",
        true,
        [],
        ["string", "string"],
        ["string", "future-type"],
        ["string", nil]
      ]

      Enum.each(invalid_types, fn invalid_type ->
        payload = %{
          "tools" => [
            strict_flat_function_tool("invalid_type_fixture", %{"type" => invalid_type})
          ]
        }

        assert {:error,
                %{
                  code: "invalid_function_parameters",
                  param: "tools.0.parameters.type"
                }} = StrictSchema.validate_public_type_vocabulary(payload)
      end)
    end

    test "rejects bogus types at every supported schema graph location" do
      cases = [
        {"root", %{"type" => "future-type"}, "tools.0.parameters.type"},
        {"properties", strict_object_schema(%{"value" => %{"type" => "future-type"}}), "tools.0.parameters.properties.value.type"},
        {"$defs", %{"type" => "string", "$defs" => %{"value" => %{"type" => "future-type"}}}, "tools.0.parameters.$defs.value.type"},
        {"definitions",
         %{
           "type" => "string",
           "definitions" => %{"value" => %{"type" => "future-type"}}
         }, "tools.0.parameters.definitions.value.type"},
        {"map items", %{"type" => "array", "items" => %{"type" => "future-type"}}, "tools.0.parameters.items.type"},
        {"tuple items",
         %{
           "type" => "array",
           "items" => [%{"type" => "string"}, %{"type" => "future-type"}]
         }, "tools.0.parameters.items.1.type"},
        {"anyOf", %{"type" => "string", "anyOf" => [%{"type" => "future-type"}]}, "tools.0.parameters.anyOf.0.type"},
        {"oneOf", %{"type" => "string", "oneOf" => [%{"type" => "future-type"}]}, "tools.0.parameters.oneOf.0.type"},
        {"allOf", %{"type" => "string", "allOf" => [%{"type" => "future-type"}]}, "tools.0.parameters.allOf.0.type"},
        {"resolved local ref",
         strict_object_schema(
           %{"value" => %{"$ref" => "#/$defs/value"}},
           %{"$defs" => %{"value" => %{"type" => "future-type"}}}
         ), "tools.0.parameters.properties.value.type"}
      ]

      Enum.each(cases, fn {_label, schema, expected_param} ->
        payload = %{"tools" => [strict_flat_function_tool("graph_fixture", schema)]}

        assert {:error, %{code: "invalid_function_parameters", param: ^expected_param}} =
                 StrictSchema.validate_public_type_vocabulary(payload)
      end)
    end

    test "checks each node type before descendants and traverses named maps in sorted order" do
      root_precedence = %{
        "type" => "future-root",
        "properties" => %{"child" => %{"type" => "future-child"}}
      }

      sorted_precedence = %{
        "type" => "string",
        "properties" => %{
          "zeta" => %{"type" => "future-zeta"},
          "alpha" => %{"type" => "future-alpha"}
        }
      }

      assert {:error, %{param: "tools.0.parameters.type"}} =
               StrictSchema.validate_public_type_vocabulary(%{
                 "tools" => [strict_flat_function_tool("root_order_fixture", root_precedence)]
               })

      assert {:error, %{param: "tools.0.parameters.properties.alpha.type"}} =
               StrictSchema.validate_public_type_vocabulary(%{
                 "tools" => [strict_flat_function_tool("sorted_order_fixture", sorted_precedence)]
               })
    end

    test "validates unused root definition tables beside a root local ref" do
      schema = %{
        "$ref" => "#/$defs/root",
        "$defs" => %{
          "root" => %{"type" => "string"},
          "unused" => %{"type" => "future-type"}
        }
      }

      assert {:error, %{param: "tools.0.parameters.$defs.unused.type"}} =
               StrictSchema.validate_public_type_vocabulary(%{
                 "tools" => [strict_flat_function_tool("root_ref_fixture", schema)]
               })
    end

    test "ignores schema-looking values under annotations and unknown keywords" do
      schema = %{
        "type" => "string",
        "default" => %{"type" => "future-default"},
        "examples" => [%{"type" => "future-example"}],
        "description" => "synthetic schema",
        "enum" => [%{"type" => "future-enum"}],
        "const" => %{"type" => "future-const"},
        "metadata" => %{"type" => "future-metadata"},
        "unknown" => %{"type" => "future-unknown"}
      }

      assert :ok =
               StrictSchema.validate_public_type_vocabulary(%{
                 "tools" => [strict_flat_function_tool("annotation_fixture", schema)]
               })
    end

    test "covers flat, nested, namespace, and structured-output strict targets" do
      cases = [
        {%{"tools" => [strict_flat_function_tool("flat_fixture", %{"type" => "future"})]}, "tools.0.parameters.type", "invalid_function_parameters"},
        {%{"tools" => [strict_nested_function_tool("nested_fixture", %{"type" => "future"})]}, "tools.0.function.parameters.type", "invalid_function_parameters"},
        {%{
           "tools" => [
             %{
               "type" => "namespace",
               "name" => "namespace_fixture",
               "description" => "Synthetic namespace",
               "tools" => [strict_flat_function_tool("child_fixture", %{"type" => "future"})]
             }
           ]
         }, "tools.0.tools.0.parameters.type", "invalid_function_parameters"},
        {%{"text" => %{"format" => strict_text_format(%{"type" => "future"})}}, "text.format.schema.type", "invalid_json_schema"},
        {%{
           "response_format" => %{
             "type" => "json_schema",
             "json_schema" => strict_json_schema(%{"type" => "future"})
           }
         }, "response_format.json_schema.schema.type", "invalid_json_schema"}
      ]

      Enum.each(cases, fn {payload, expected_param, expected_code} ->
        assert {:error, %{code: ^expected_code, param: ^expected_param}} =
                 StrictSchema.validate_public_type_vocabulary(payload)
      end)

      assert :ok =
               StrictSchema.validate_public_type_vocabulary(%{
                 "tools" => [
                   %{
                     "type" => "function",
                     "name" => "non_strict_fixture",
                     "parameters" => %{"type" => "future"},
                     "strict" => false
                   }
                 ]
               })
    end
  end

  describe "validate_public_root_contract/1" do
    test "rejects every non-concrete object root through every strict target layout" do
      invalid_roots = [
        {"omitted type", %{"properties" => %{}, "required" => [], "additionalProperties" => false}},
        {"primitive", %{"type" => "string"}},
        {"array", %{"type" => "array", "items" => %{"type" => "string"}}},
        {"singleton object type array", %{"type" => ["object"]}},
        {"nullable object type array", %{"type" => ["object", "null"]}},
        {"root local ref",
         %{
           "$ref" => "#/$defs/root",
           "$defs" => %{"root" => strict_object_schema(%{})}
         }},
        {"object with root local ref",
         strict_object_schema(%{}, %{
           "$ref" => "#/$defs/root",
           "$defs" => %{"root" => strict_object_schema(%{})}
         })},
        {"root anyOf",
         %{
           "anyOf" => [strict_object_schema(%{}), strict_object_schema(%{})]
         }},
        {"object with root anyOf",
         strict_object_schema(%{}, %{
           "anyOf" => [strict_object_schema(%{}), strict_object_schema(%{})]
         })}
      ]

      Enum.each(invalid_roots, fn {_root_label, schema} ->
        Enum.each(strict_target_payloads(schema), fn {_target_label, payload, code, param} ->
          assert {:error, %{status: 400, code: ^code, param: ^param}} =
                   StrictSchema.validate_public_root_contract(payload)
        end)
      end)
    end

    test "accepts concrete object roots with supported nested schema families in every layout" do
      valid_roots = [
        {"$defs",
         strict_object_schema(
           %{"value" => %{"$ref" => "#/$defs/value"}},
           %{"$defs" => %{"value" => %{"type" => "string"}}}
         )},
        {"definitions",
         strict_object_schema(
           %{"enabled" => %{"$ref" => "#/definitions/enabled"}},
           %{"definitions" => %{"enabled" => %{"type" => "boolean"}}}
         )},
        {"nested local refs",
         strict_object_schema(
           %{"node" => %{"$ref" => "#/$defs/node"}},
           %{
             "$defs" => %{
               "node" => strict_object_schema(%{"leaf" => %{"$ref" => "#/$defs/leaf"}}),
               "leaf" => %{"type" => "integer"}
             }
           }
         )},
        {"nested arrays primitives and nullable unions",
         strict_object_schema(%{
           "entries" => %{
             "type" => "array",
             "items" =>
               strict_object_schema(%{
                 "label" => %{"type" => "string"},
                 "score" => %{"type" => ["number", "null"]}
               })
           },
           "active" => %{"type" => "boolean"}
         })},
        {"nested combinators",
         strict_object_schema(%{
           "choice" => %{
             "type" => "string",
             "anyOf" => [%{"type" => "string"}],
             "oneOf" => [%{"type" => "string"}],
             "allOf" => [%{"type" => "string"}]
           }
         })}
      ]

      Enum.each(valid_roots, fn {_root_label, schema} ->
        Enum.each(strict_target_payloads(schema), fn {_target_label, payload, _code, _param} ->
          assert :ok = StrictSchema.validate_public_type_vocabulary(payload)
          assert :ok = StrictSchema.validate_public_root_contract(payload)
          assert :ok = StrictSchema.validate(payload)
        end)
      end)
    end

    test "accepts productive recursive local refs in every strict target layout" do
      schema =
        strict_object_schema(
          %{"node" => %{"$ref" => "#/$defs/node"}},
          %{
            "$defs" => %{
              "node" => strict_object_schema(%{"next" => %{"$ref" => "#/$defs/node"}})
            }
          }
        )

      Enum.each(strict_target_payloads(schema), fn {_target_label, payload, _code, _param} ->
        assert :ok = StrictSchema.validate_public_type_vocabulary(payload)
        assert :ok = StrictSchema.validate_public_root_contract(payload)
        assert :ok = StrictSchema.validate_public(payload)
      end)
    end

    test "generic validation retains productive recursive-ref rejection" do
      schema =
        strict_object_schema(
          %{"node" => %{"$ref" => "#/$defs/node"}},
          %{
            "$defs" => %{
              "node" => strict_object_schema(%{"next" => %{"$ref" => "#/$defs/node"}})
            }
          }
        )

      assert {:error,
              %{
                code: "invalid_function_parameters",
                param: "tools.0.parameters.properties.node.properties.next.$ref"
              }} =
               StrictSchema.validate(%{
                 "tools" => [strict_flat_function_tool("generic_recursive_fixture", schema)]
               })
    end

    test "accepts recursion through the document root in every strict target layout" do
      schema = strict_object_schema(%{"children" => %{"type" => "array", "items" => %{"$ref" => "#"}}})

      Enum.each(strict_target_payloads(schema), fn {target_label, payload, code, param} ->
        assert :ok = StrictSchema.validate_public_type_vocabulary(payload), target_label
        assert :ok = StrictSchema.validate_public(payload), target_label

        native_param = param <> ".properties.children.items.$ref"
        assert {:error, %{code: ^code, param: ^native_param}} = StrictSchema.validate(payload)
      end)
    end

    test "refuses a root that is only a ref to itself" do
      payload = structured_output_payload(%{"$ref" => "#"})

      assert {:error, %{param: "text.format.schema.$ref"}} = StrictSchema.validate_public_type_vocabulary(payload)
      assert {:error, %{param: "text.format.schema.$ref"}} = StrictSchema.validate(payload)
    end

    test "names the reason a local ref is refused" do
      for {ref, reason} <- [
            {"#/$defs/%zz", "malformed local $ref fragment"},
            {"#/other/x", "$ref must point into $defs or definitions"},
            {"https://example.com/schema#/$defs/x", "$ref must be a local JSON Pointer fragment"}
          ] do
        payload = structured_output_payload(strict_object_schema(%{"value" => %{"$ref" => ref}}))

        assert {:error, %{param: "text.format.schema.properties.value.$ref", message: message}} = StrictSchema.validate_public(payload)
        assert message =~ reason
      end
    end

    test "accepts productive recursion through an alias definition in either property order" do
      definitions = %{
        "alias" => %{"$ref" => "#/$defs/node"},
        "node" => strict_object_schema(%{"next" => %{"$ref" => "#/$defs/alias"}})
      }

      for {first, second} <- [{"alias", "node"}, {"node", "alias"}] do
        properties = %{"a" => %{"$ref" => "#/$defs/" <> first}, "b" => %{"$ref" => "#/$defs/" <> second}}
        payload = structured_output_payload(strict_object_schema(properties, %{"$defs" => definitions}))

        assert :ok = StrictSchema.validate_public(payload)
        assert {:error, %{code: "invalid_json_schema"}} = StrictSchema.validate(payload)
      end
    end

    test "refuses alias definitions that only lead back to each other" do
      definitions = %{"first" => %{"$ref" => "#/$defs/second"}, "second" => %{"$ref" => "#/$defs/first"}}
      payload = structured_output_payload(strict_object_schema(%{"value" => %{"$ref" => "#/$defs/first"}}, %{"$defs" => definitions}))

      assert {:error, %{code: "invalid_json_schema", param: "text.format.schema.properties.value.$ref", message: message}} = StrictSchema.validate_public(payload)
      assert message =~ "circular local $ref"
    end

    # Walking a definition again at every ref costs 2^levels for the chain and
    # about n! for the recursive definitions; the work is measured in reductions
    # because wall time depends on the machine.
    test "validation work stays proportional to the schema when definitions share refs" do
      chain = structured_output_payload(shared_ref_chain_schema(14))

      assert_reductions_below(500_000, fn -> StrictSchema.validate(chain) end)
      assert_reductions_below(500_000, fn -> StrictSchema.validate_public(chain) end)
      assert_reductions_below(500_000, fn -> StrictSchema.validate_public(structured_output_payload(mutually_recursive_schema(6))) end)
      assert_reductions_below(3_000_000, fn -> StrictSchema.validate_public(structured_output_payload(mutually_recursive_schema(30))) end)
    end

    # A ref to an alias that is still being validated used to walk the whole
    # alias chain again, and every further ref to it did the same.
    test "validation work stays proportional to the schema when recursive refs lead through an alias chain" do
      assert_reductions_below(4_000_000, fn -> StrictSchema.validate_public(structured_output_payload(alias_chain_schema(300, fn _index -> 1 end))) end)
      assert_reductions_below(4_000_000, fn -> StrictSchema.validate_public(structured_output_payload(alias_chain_schema(300, & &1))) end)
      assert_reductions_below(4_000_000, fn -> StrictSchema.validate_public_type_vocabulary(structured_output_payload(alias_chain_schema(300, fn _index -> 1 end))) end)
    end

    test "validation work stays proportional to the schema when refs lead into overlapping parts of it" do
      leaf = strict_object_schema(Map.new(1..1_000, &{"leaf_#{&1}", %{"type" => "string"}}))
      nested = Enum.reduce(1..100, leaf, fn _level, child -> %{"type" => "array", "items" => child} end)
      refs = Map.new(1..100, &{"level_#{&1}", %{"$ref" => "#/$defs/nested" <> String.duplicate("/items", &1)}})
      payload = structured_output_payload(strict_object_schema(refs, %{"$defs" => %{"nested" => nested}}))

      for validate <- [&StrictSchema.validate/1, &StrictSchema.validate_public/1, &StrictSchema.validate_public_type_vocabulary/1] do
        assert_reductions_below(1_500_000, fn -> validate.(payload) end)
      end
    end

    # Each ref leads to a level that is still open, so it has to complete the
    # levels below it without going through them again.
    test "validation work stays proportional to the schema when refs lead back into its open levels" do
      refs = Enum.map(1..60, &%{"$ref" => "#/$defs/deep" <> String.duplicate("/items", &1)})
      deep = Enum.reduce(1..2_000, %{"anyOf" => refs}, fn _level, child -> %{"type" => "array", "items" => child} end)
      payload = structured_output_payload(strict_object_schema(%{"root" => %{"$ref" => "#/$defs/deep"}}, %{"$defs" => %{"deep" => deep}}))

      for validate <- [&StrictSchema.validate_public/1, &StrictSchema.validate_public_type_vocabulary/1] do
        assert_reductions_below(1_500_000, fn -> validate.(payload) end)
      end
    end

    test "bounds the error path of a schema whose refs lead back into its open levels" do
      depth = 400
      levels = Enum.map(1..40, &%{"$ref" => "#/$defs/a" <> String.duplicate("/items", &1)})
      innermost = %{"anyOf" => levels ++ [%{"type" => ""}]}
      chain = Enum.reduce(1..depth, innermost, fn _level, inner -> %{"type" => "array", "items" => inner} end)
      schema = strict_object_schema(%{"value" => %{"$ref" => "#/$defs/a"}}, %{"$defs" => %{"a" => chain}})

      assert {:error, %{status: 400, param: param}} = StrictSchema.validate_public(tool_payload(schema))
      assert String.starts_with?(param, "tools.0.parameters.")
      assert String.ends_with?(param, "...")
      assert byte_size(param) < 4_200
    end

    test "refusing a schema whose refs lead back into its open levels costs in proportion to its size" do
      # Twice the depth holds twice the refs, each to a level a few further up.
      work = fn depth ->
        levels = Enum.map(1..div(depth, 25), &%{"$ref" => "#/$defs/a" <> String.duplicate("/items", &1)})
        innermost = %{"anyOf" => levels ++ [%{"type" => ""}]}
        chain = Enum.reduce(1..depth, innermost, fn _level, inner -> %{"type" => "array", "items" => inner} end)
        payload = tool_payload(strict_object_schema(%{"value" => %{"$ref" => "#/$defs/a"}}, %{"$defs" => %{"a" => chain}}))
        {:reductions, before_count} = Process.info(self(), :reductions)
        assert {:error, %{param: _param}} = StrictSchema.validate_public(payload)
        {:reductions, after_count} = Process.info(self(), :reductions)
        {after_count - before_count, payload |> CodexPooler.JSON.encode!() |> byte_size()}
      end

      work.(500)
      {small, small_bytes} = work.(2_000)
      {large, large_bytes} = work.(8_000)
      assert large / large_bytes < 1.3 * small / small_bytes
    end

    test "bounds the error path by whole segments" do
      long = String.duplicate("n", 5_000)
      assert {:error, %{param: "tools.0.parameters.properties...."}} = StrictSchema.validate_public(tool_payload(strict_object_schema(%{long => %{"type" => ""}})))
    end

    test "names the whole path of an error that stays below the bound" do
      chain = Enum.reduce(1..200, %{"type" => ""}, fn _level, inner -> %{"type" => "array", "items" => inner} end)

      assert {:error, %{param: param}} = StrictSchema.validate_public(tool_payload(strict_object_schema(%{"value" => chain})))
      assert param == "tools.0.parameters.properties.value" <> String.duplicate(".items", 200) <> ".type"
    end

    test "does not apply the public root contract to non-strict or generic schemas" do
      array_schema = %{"type" => "array", "items" => %{"type" => "string"}}

      root_ref_schema = %{
        "$ref" => "#/$defs/root",
        "$defs" => %{"root" => strict_object_schema(%{})}
      }

      assert :ok =
               StrictSchema.validate_public_root_contract(%{
                 "tools" => [
                   %{
                     "type" => "function",
                     "name" => "non_strict_fixture",
                     "parameters" => array_schema,
                     "strict" => false
                   }
                 ]
               })

      assert :ok =
               StrictSchema.validate(%{
                 "tools" => [strict_flat_function_tool("generic_array_fixture", array_schema)]
               })

      assert :ok =
               StrictSchema.validate(%{
                 "tools" => [strict_flat_function_tool("generic_ref_fixture", root_ref_schema)]
               })
    end
  end

  describe "repair_direct_responses_function_tools/1" do
    test "returns a new map with nested object and array types repaired bottom-up" do
      parameters =
        strict_object_schema(%{
          "config" => %{
            "additionalProperties" => false,
            "properties" => %{
              "entries" => %{
                "items" => %{
                  "additionalProperties" => false,
                  "properties" => %{"value" => %{"type" => "string"}},
                  "required" => ["value"]
                }
              }
            },
            "required" => ["entries"]
          }
        })

      payload = %{"tools" => [strict_flat_function_tool("repair_fixture", parameters)]}
      snapshot = payload

      assert {:ok, repaired} = StrictSchema.repair_direct_responses_function_tools(payload)
      assert payload == snapshot
      refute repaired == payload

      repaired_config =
        get_in(repaired, ["tools", Access.at(0), "parameters", "properties", "config"])

      assert repaired_config["type"] == "object"
      assert get_in(repaired_config, ["properties", "entries", "type"]) == "array"

      assert get_in(repaired_config, ["properties", "entries", "items", "type"]) ==
               "object"

      assert :ok = StrictSchema.validate(repaired)
    end

    test "repairs candidates whose strict children resolve through root local definitions" do
      parameters =
        strict_object_schema(
          %{
            "candidate" => %{
              "additionalProperties" => false,
              "properties" => %{"value" => %{"$ref" => "#/$defs/value"}},
              "required" => ["value"]
            }
          },
          %{"$defs" => %{"value" => %{"type" => "string"}}}
        )

      payload = %{"tools" => [strict_flat_function_tool("local_ref_repair_fixture", parameters)]}

      assert {:ok, repaired} = StrictSchema.repair_direct_responses_function_tools(payload)

      assert get_in(repaired, [
               "tools",
               Access.at(0),
               "parameters",
               "properties",
               "candidate",
               "type"
             ]) == "object"

      assert :ok = StrictSchema.validate(repaired)
    end

    # Every untyped candidate used to walk the definitions it refers to again.
    test "repair work does not multiply the candidates by the definitions they share" do
      schema = shared_definition_candidates_schema(100, 30, %{})
      flat = %{"tools" => [strict_flat_function_tool("shared_flat_fixture", schema)]}
      namespaced = %{"tools" => [%{"type" => "namespace", "name" => "shared_namespace_fixture", "tools" => [strict_flat_function_tool("shared_child_fixture", schema)]}]}

      for payload <- [flat, namespaced] do
        assert_reductions_below(8_000_000, fn ->
          assert {:ok, repaired} = StrictSchema.repair_direct_responses_function_tools(payload)
          assert :ok = StrictSchema.validate_public(repaired)
        end)
      end
    end

    test "repair work stays bounded when a shared definition is invalid" do
      schema = shared_definition_candidates_schema(100, 30, %{"node_30" => %{"type" => 7}})
      payload = %{"tools" => [strict_flat_function_tool("shared_invalid_fixture", schema)]}

      assert_reductions_below(8_000_000, fn ->
        assert {:error, %{code: "invalid_function_parameters", param: "tools.0.parameters.properties.candidate_001.type"}} = StrictSchema.repair_direct_responses_function_tools(payload)
        :ok
      end)
    end

    # A `$ref` beside definition tables has no verdict to share; one that no
    # candidate reaches must not stop the others from sharing theirs.
    test "repair work stays bounded beside a definition whose verdict depends on its position" do
      positional = %{"$ref" => "#/$defs/node_1", "$defs" => %{}}
      schema = 100 |> shared_definition_candidates_schema(30, %{}) |> Map.put("x-annotation", [positional, %{"$ref" => "#/x-annotation/0"}, %{"$ref" => "#/$defs/text/x-annotation"}])
      schema = put_in(schema, ["$defs", "text"], %{"type" => "string", "x-annotation" => positional})
      payload = %{"tools" => [strict_flat_function_tool("shared_positional_fixture", schema)]}

      assert_reductions_below(8_000_000, fn ->
        assert {:ok, repaired} = StrictSchema.repair_direct_responses_function_tools(payload)
        StrictSchema.validate_public(repaired)
      end)
    end

    # Nothing is judged for a tool that has nothing to repair, not even refs that
    # only appear in places no schema position leads to.
    test "a tool without a repair candidate costs only its validation" do
      big = strict_object_schema(Map.new(1..1_000, &{"leaf_#{&1}", %{"type" => "string"}}))
      failing = Map.new(1..500, &{"failing_#{&1}", strict_object_schema(%{"a" => %{"$ref" => "#/$defs/big"}, "b" => %{}})})
      holder = %{"type" => "string", "default" => failing, "examples" => Enum.map(1..500, &%{"$ref" => "#/$defs/holder/default/failing_#{&1}"})}

      assert_repair_reductions_below(2_000_000, strict_object_schema(%{"value" => %{"type" => "string"}}, %{"$defs" => %{"big" => big, "holder" => holder}}))
    end

    # Each failing definition reaches the large valid one first, so what a
    # refused walk learned about valid definitions has to survive it.
    test "repair work does not multiply failing definitions by the valid one they share" do
      failing = Map.new(1..200, &{"failing_#{&1}", strict_object_schema(%{"a" => %{"$ref" => "#/$defs/node_1"}, "b" => %{}})})
      schema = shared_definition_candidates_schema(200, 40, failing)
      properties = Map.new(schema["properties"], fn {"candidate_" <> number = name, candidate} -> {name, put_in(candidate, ["properties", "value", "$ref"], "#/$defs/failing_#{String.to_integer(number)}")} end)

      assert_reductions_below(3_000_000, fn ->
        assert {:error, %{param: "tools.0.parameters.properties.candidate_001.type"}} = StrictSchema.repair_direct_responses_function_tools(tool_payload(%{schema | "properties" => properties}))
        :ok
      end)
    end

    # The `$ref` beside `$defs` sits at a fixed place inside each definition, so
    # it does not make the verdict on the definition depend on who refers to it.
    test "repair work does not multiply candidates by definitions that hold a ref beside definition tables" do
      refs = Enum.map(1..40, &%{"$ref" => "#/$defs/node_#{&1}"})
      node = strict_object_schema(%{"parameters" => %{"$ref" => "#/$defs/node_1", "$defs" => %{}}, "child" => %{"anyOf" => refs}})
      schema = shared_definition_candidates_schema(200, 40, Map.new(1..40, &{"node_#{&1}", node}))

      assert_repair_reductions_below(5_000_000, schema)
    end

    test "repair work does not multiply candidates by definitions held under a key named $ref" do
      refs = Enum.map(1..40, &%{"$ref" => "#/$defs/$ref/properties/node_#{&1}"})
      node = strict_object_schema(%{"child" => %{"anyOf" => refs}})
      candidate = Map.delete(strict_object_schema(%{"value" => hd(refs)}), "type")
      candidates = strict_object_schema(Map.new(1..200, &{"candidate_#{&1}", candidate}))
      schema = strict_object_schema(%{"$ref" => candidates}, %{"$defs" => %{"$ref" => strict_object_schema(Map.new(1..40, &{"node_#{&1}", node}))}})

      assert_repair_reductions_below(6_000_000, schema)
    end

    test "repair work does not multiply the depth of nested candidates by what the innermost one holds" do
      leaf = strict_object_schema(Map.new(1..1_000, &{"leaf_#{&1}", %{"type" => "string"}}))
      nested = Enum.reduce(1..100, leaf, fn _level, child -> %{"items" => child} end)

      assert_repair_reductions_below(3_000_000, strict_object_schema(%{"nested" => nested}))
    end

    # Whether these candidates are valid depends on which ref to the definition
    # named `parameters` a walk meets first, so each one would need a walk of its
    # own through definitions that lead back to that one.
    test "repair work does not multiply candidates by definitions that hold a ref allowed at another position" do
      ref = %{"$ref" => "#/$defs/parameters"}
      node = fn index -> strict_object_schema(%{"parameters" => ref, "child" => %{"anyOf" => Enum.map(1..40, &%{"$ref" => "#/$defs/node_#{&1}"})}, "index" => %{"type" => "string", "enum" => [index]}}) end
      definitions = 1..40 |> Map.new(&{"node_#{&1}", node.(&1)}) |> Map.put("parameters", %{"$ref" => "#/$defs/node_1", "$defs" => %{}})
      schema = fn candidate -> strict_object_schema(Map.new(1..400, &{"candidate_#{&1}", Map.delete(strict_object_schema(candidate), "type")}), %{"$defs" => definitions}) end

      assert_repair_reductions_below(20_000_000, schema.(%{"parameters" => ref}))

      assert_reductions_below(20_000_000, fn ->
        assert {:error, %{param: "tools.0.parameters.properties.candidate_1.type"}} = StrictSchema.repair_direct_responses_function_tools(tool_payload(schema.(%{"parameters" => ref, "value" => ref})))
        :ok
      end)
    end

    test "a definition allowed at one position stays refused at the others in every order and number" do
      ref = %{"$ref" => "#/$defs/parameters"}
      alias_ref = %{"$ref" => "#/$defs/alias"}
      defs = %{"parameters" => %{"$ref" => "#/$defs/text", "$defs" => %{}}, "alias" => ref, "text" => %{"type" => "string"}}
      allowed = Map.delete(strict_object_schema(%{"parameters" => ref}), "type")
      schema = fn properties -> tool_payload(strict_object_schema(properties, %{"$defs" => Map.delete(defs, "alias")})) end

      for name <- ["a", "z"] do
        assert {:error, %{param: "tools.0.parameters.properties." <> ^name}} = StrictSchema.validate_public(schema.(%{"parameters" => ref, name => ref}))
      end

      # Following the alias under `parameters` does not vouch for the alias itself.
      through_alias = tool_payload(strict_object_schema(%{"parameters" => alias_ref}, %{"$defs" => defs}))
      assert {:error, %{param: "tools.0.parameters.$defs.alias"}} = StrictSchema.validate_public(through_alias)
      assert {:error, %{param: "tools.0.parameters.$defs.alias"}} = StrictSchema.validate_public_type_vocabulary(through_alias)

      for count <- [1, 15, 16, 17, 40], other <- ["a_v", "v"] do
        candidates = Map.new(1..count, &{"c#{&1}", allowed})
        assert {:ok, repaired} = StrictSchema.repair_direct_responses_function_tools(schema.(candidates))
        assert get_in(repaired, ["tools", Access.at(0), "parameters", "properties", "c1", "type"]) == "object"

        refused = Map.delete(strict_object_schema(%{other => ref, "parameters" => ref}), "type")
        assert {:error, %{param: "tools.0.parameters.properties.z.type"}} = StrictSchema.repair_direct_responses_function_tools(schema.(Map.put(candidates, "z", refused)))
      end
    end

    test "a repaired candidate does not validate an invalid definition for the next one" do
      untyped = strict_object_evidence()
      candidate = fn ref -> Map.put(strict_object_evidence(), "properties", %{"value" => ref}) end

      parameters =
        strict_object_schema(
          %{
            "a_valid" => candidate.(%{"$ref" => "#/$defs/valid"}),
            "b_untyped" => candidate.(%{"$ref" => "#/$defs/untyped"}),
            "c_reaches_untyped" => candidate.(%{"$ref" => "#/$defs/reaches_untyped"}),
            "d_valid" => candidate.(%{"$ref" => "#/$defs/valid"})
          },
          %{
            "$defs" => %{
              "valid" => strict_object_schema(%{"again" => %{"$ref" => "#/$defs/valid"}}),
              "untyped" => untyped,
              "reaches_untyped" => strict_object_schema(%{"valid" => %{"$ref" => "#/$defs/valid"}, "untyped" => %{"$ref" => "#/$defs/untyped"}})
            }
          }
        )

      payload = %{"tools" => [strict_flat_function_tool("stale_memo_fixture", parameters)]}

      assert {:error, %{param: "tools.0.parameters.properties.b_untyped.type"}} = StrictSchema.repair_direct_responses_function_tools(payload)

      only_reaches = update_in(payload, ["tools", Access.at(0), "parameters"], &(&1 |> Map.update!("properties", fn properties -> Map.delete(properties, "b_untyped") end) |> Map.put("required", ~w(a_valid c_reaches_untyped d_valid))))
      assert {:error, %{param: "tools.0.parameters.properties.c_reaches_untyped.type"}} = StrictSchema.repair_direct_responses_function_tools(only_reaches)
    end

    # The nodes a strict target allows beside a root `$ref` are also accepted at
    # a property named `parameters`, so a definition of that shape is valid in
    # one place and not in another and its verdict cannot be shared.
    test "a definition accepted only under a property named parameters stays invalid elsewhere" do
      candidate = fn name -> %{"properties" => %{name => %{"$ref" => "#/$defs/alias"}}, "required" => [name], "additionalProperties" => false} end

      parameters =
        strict_object_schema(
          %{"first" => candidate.("parameters"), "second" => candidate.("value")},
          %{"$defs" => %{"alias" => %{"$ref" => "#/$defs/text", "$defs" => %{}}, "text" => %{"type" => "string"}}}
        )

      payload = %{"tools" => [strict_flat_function_tool("positional_fixture", parameters)]}
      assert {:error, %{param: "tools.0.parameters.properties.second.type"}} = StrictSchema.repair_direct_responses_function_tools(payload)
    end

    test "repairs strict namespace child functions but not the parameters root" do
      parameters =
        strict_object_schema(%{
          "nested" => %{
            "additionalProperties" => false,
            "properties" => %{},
            "required" => []
          }
        })

      payload = %{
        "tools" => [
          %{
            "type" => "namespace",
            "name" => "namespace_fixture",
            "description" => "Synthetic namespace",
            "tools" => [strict_flat_function_tool("namespace_repair_fixture", parameters)]
          }
        ]
      }

      assert {:ok, repaired} = StrictSchema.repair_direct_responses_function_tools(payload)

      assert get_in(repaired, [
               "tools",
               Access.at(0),
               "tools",
               Access.at(0),
               "parameters",
               "properties",
               "nested",
               "type"
             ]) == "object"

      rootless_payload = %{
        "tools" => [
          strict_flat_function_tool("root_guard_fixture", %{
            "additionalProperties" => false,
            "properties" => %{},
            "required" => []
          })
        ]
      }

      assert {:error, %{param: "tools.0.parameters.type"}} =
               StrictSchema.repair_direct_responses_function_tools(rootless_payload)

      refute get_in(rootless_payload, ["tools", Access.at(0), "parameters"])
             |> Map.has_key?("type")
    end

    test "leaves every explicit type form unchanged and delegates rejection by policy" do
      cases = [
        {"bogus", "future-type", :public_error},
        {"blank", "", :generic_error},
        {"null", nil, :generic_error},
        {"duplicate union", ["object", "object"], :public_error},
        {"invalid union", ["object", nil], :generic_error},
        {"valid unique union", ["object", "null"], :ok}
      ]

      Enum.each(cases, fn {_label, type, expected} ->
        candidate =
          strict_object_evidence()
          |> Map.put("type", type)

        payload = guard_payload(candidate)
        snapshot = payload
        result = StrictSchema.repair_direct_responses_function_tools(payload)

        assert payload == snapshot

        case expected do
          :ok ->
            assert {:ok, ^payload} = result
            assert :ok = StrictSchema.validate_public_type_vocabulary(payload)

          :public_error ->
            assert {:ok, ^payload} = result

            assert {:error, %{param: "tools.0.parameters.properties.candidate.type"}} =
                     StrictSchema.validate_public_type_vocabulary(payload)

          :generic_error ->
            assert {:error, %{param: "tools.0.parameters.properties.candidate.type"}} = result
        end
      end)
    end

    test "keeps ref and definition subtrees opaque" do
      ref_payload = %{
        "tools" => [
          strict_flat_function_tool(
            "ref_guard_fixture",
            strict_object_schema(
              %{"candidate" => %{"$ref" => "#/$defs/candidate"}},
              %{"$defs" => %{"candidate" => strict_object_evidence()}}
            )
          )
        ]
      }

      ref_snapshot = ref_payload

      assert {:error, %{param: "tools.0.parameters.properties.candidate.type"}} =
               StrictSchema.repair_direct_responses_function_tools(ref_payload)

      assert ref_payload == ref_snapshot

      Enum.each(["$defs", "definitions"], fn definition_key ->
        definition_payload = %{
          "tools" => [
            strict_flat_function_tool(
              "definition_guard_fixture",
              strict_object_schema(%{}, %{
                definition_key => %{"candidate" => strict_object_evidence()}
              })
            )
          ]
        }

        definition_snapshot = definition_payload
        expected_param = "tools.0.parameters.#{definition_key}.candidate.type"

        assert {:error, %{param: ^expected_param}} =
                 StrictSchema.repair_direct_responses_function_tools(definition_payload)

        assert definition_payload == definition_snapshot
      end)
    end

    test "keeps combinator nodes and all their descendants opaque" do
      Enum.each(~w(anyOf oneOf allOf), fn combinator ->
        candidate = %{
          "type" => "string",
          combinator => [strict_object_evidence()]
        }

        payload = guard_payload(candidate)
        snapshot = payload
        expected_param = "tools.0.parameters.properties.candidate.#{combinator}.0.type"

        assert {:error, %{param: ^expected_param}} =
                 StrictSchema.repair_direct_responses_function_tools(payload)

        assert payload == snapshot
      end)
    end

    test "does not repair ambiguous or structurally incomplete evidence" do
      cases = [
        {"mixed evidence", Map.put(strict_object_evidence(), "items", %{"type" => "string"})},
        {"missing additionalProperties", Map.delete(strict_object_evidence(), "additionalProperties")},
        {"additionalProperties true", Map.put(strict_object_evidence(), "additionalProperties", true)},
        {"missing required", Map.delete(strict_object_evidence(), "required")},
        {"duplicate required",
         %{
           "properties" => %{"value" => %{"type" => "string"}},
           "required" => ["value", "value"],
           "additionalProperties" => false
         }},
        {"required coverage gap",
         %{
           "properties" => %{
             "value" => %{"type" => "string"},
             "other" => %{"type" => "string"}
           },
           "required" => ["value"],
           "additionalProperties" => false
         }},
        {"tuple items", %{"items" => [%{"type" => "string"}]}},
        {"invalid array child", %{"items" => %{}}}
      ]

      Enum.each(cases, fn {_label, candidate} ->
        payload = guard_payload(candidate)
        snapshot = payload

        assert {:error, %{param: "tools.0.parameters.properties.candidate.type"}} =
                 StrictSchema.repair_direct_responses_function_tools(payload)

        assert payload == snapshot
      end)
    end

    test "never traverses schema-looking annotations or arbitrary map values" do
      candidate = %{
        "type" => "string",
        "default" => strict_object_evidence(),
        "examples" => [strict_object_evidence()],
        "metadata" => %{"schema" => strict_object_evidence()},
        "unknown" => strict_object_evidence()
      }

      payload = guard_payload(candidate)
      snapshot = payload

      assert {:ok, ^payload} = StrictSchema.repair_direct_responses_function_tools(payload)
      assert payload == snapshot
    end

    test "does not repair non-strict, nested native, or structured-output targets" do
      candidate = strict_object_evidence()

      non_strict_payload = %{
        "tools" => [
          %{
            "type" => "function",
            "name" => "non_strict_fixture",
            "parameters" => candidate,
            "strict" => false
          }
        ]
      }

      assert {:ok, ^non_strict_payload} =
               StrictSchema.repair_direct_responses_function_tools(non_strict_payload)

      native_payload = %{
        "tools" => [
          strict_nested_function_tool(
            "native_fixture",
            strict_object_schema(%{"candidate" => candidate})
          )
        ]
      }

      native_snapshot = native_payload

      assert {:error, %{param: "tools.0.function.parameters.properties.candidate.type"}} =
               StrictSchema.repair_direct_responses_function_tools(native_payload)

      assert native_payload == native_snapshot

      structured_payload = %{
        "text" => %{
          "format" => strict_text_format(strict_object_schema(%{"candidate" => candidate}))
        }
      }

      structured_snapshot = structured_payload

      assert {:error, %{param: "text.format.schema.properties.candidate.type"}} =
               StrictSchema.repair_direct_responses_function_tools(structured_payload)

      assert structured_payload == structured_snapshot

      response_format_payload = %{
        "response_format" => %{
          "type" => "json_schema",
          "json_schema" => strict_json_schema(strict_object_schema(%{"candidate" => candidate}))
        }
      }

      response_format_snapshot = response_format_payload

      assert {:error, %{param: "response_format.json_schema.schema.properties.candidate.type"}} =
               StrictSchema.repair_direct_responses_function_tools(response_format_payload)

      assert response_format_payload == response_format_snapshot
    end
  end

  defp strict_flat_function_tool(name, parameters) do
    %{
      "type" => "function",
      "name" => name,
      "parameters" => parameters,
      "strict" => true
    }
  end

  defp strict_nested_function_tool(name, parameters) do
    %{
      "type" => "function",
      "function" => %{
        "name" => name,
        "parameters" => parameters,
        "strict" => true
      }
    }
  end

  defp strict_object_schema(properties, extra \\ %{}) do
    Map.merge(
      %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => properties,
        "required" => properties |> Map.keys() |> Enum.sort()
      },
      extra
    )
  end

  defp strict_object_evidence do
    %{
      "additionalProperties" => false,
      "properties" => %{"value" => %{"type" => "string"}},
      "required" => ["value"]
    }
  end

  defp guard_payload(candidate) do
    %{
      "tools" => [
        strict_flat_function_tool(
          "guard_fixture",
          strict_object_schema(%{"candidate" => candidate})
        )
      ]
    }
  end

  defp strict_text_format(schema) do
    %{
      "type" => "json_schema",
      "name" => "fixture_schema",
      "strict" => true,
      "schema" => schema
    }
  end

  defp strict_json_schema(schema) do
    %{
      "name" => "fixture_schema",
      "strict" => true,
      "schema" => schema
    }
  end

  defp structured_output_payload(schema), do: %{"text" => %{"format" => strict_text_format(schema)}}

  defp shared_ref_chain_schema(levels) do
    definitions =
      Map.new(1..levels, fn level ->
        next = if level == levels, do: %{"type" => "string"}, else: %{"$ref" => "#/$defs/level_#{level + 1}"}
        {"level_#{level}", strict_object_schema(%{"left" => next, "right" => next})}
      end)

    strict_object_schema(%{"root" => %{"$ref" => "#/$defs/level_1"}}, %{"$defs" => definitions})
  end

  defp mutually_recursive_schema(count) do
    refs = Enum.map(1..count, &%{"$ref" => "#/$defs/node_#{&1}"})
    node = strict_object_schema(%{"kind" => %{"type" => "string"}, "child" => %{"anyOf" => refs ++ [%{"type" => "null"}]}})

    strict_object_schema(%{"root" => %{"anyOf" => refs}}, %{"$defs" => Map.new(1..count, &{"node_#{&1}", node})})
  end

  # alias_1 -> alias_2 -> ... -> an object whose properties each refer back into the chain.
  defp alias_chain_schema(length, target) do
    object = strict_object_schema(Map.new(1..(length - 1), &{"property_#{&1}", %{"$ref" => "#/$defs/alias_#{target.(&1)}"}}))
    definitions = Map.new(1..length, &{"alias_#{&1}", if(&1 == length, do: object, else: %{"$ref" => "#/$defs/alias_#{&1 + 1}"})})

    strict_object_schema(%{"root" => %{"$ref" => "#/$defs/alias_1"}}, %{"$defs" => definitions})
  end

  defp shared_definition_candidates_schema(candidates, definitions, overrides) do
    refs = Enum.map(1..definitions, &%{"$ref" => "#/$defs/node_#{&1}"})
    node = strict_object_schema(%{"child" => %{"type" => "array", "items" => %{"anyOf" => refs}}})
    candidate = Map.delete(strict_object_schema(%{"value" => %{"$ref" => "#/$defs/node_1"}}), "type")
    properties = Map.new(1..candidates, &{"candidate_" <> String.pad_leading("#{&1}", 3, "0"), candidate})

    strict_object_schema(properties, %{"$defs" => 1..definitions |> Map.new(&{"node_#{&1}", node}) |> Map.merge(overrides)})
  end

  defp tool_payload(schema), do: %{"tools" => [strict_flat_function_tool("repair_work_fixture", schema)]}

  defp assert_repair_reductions_below(limit, schema) do
    assert_reductions_below(limit, fn ->
      assert {:ok, repaired} = StrictSchema.repair_direct_responses_function_tools(tool_payload(schema))
      StrictSchema.validate_public(repaired)
    end)
  end

  defp assert_reductions_below(limit, validation) do
    {:reductions, before_count} = Process.info(self(), :reductions)
    assert :ok = validation.()
    {:reductions, after_count} = Process.info(self(), :reductions)

    assert after_count - before_count < limit
  end

  defp strict_target_payloads(schema) do
    [
      {"text format", %{"text" => %{"format" => strict_text_format(schema)}}, "invalid_json_schema", "text.format.schema"},
      {"response format",
       %{
         "response_format" => %{
           "type" => "json_schema",
           "json_schema" => strict_json_schema(schema)
         }
       }, "invalid_json_schema", "response_format.json_schema.schema"},
      {"flat function", %{"tools" => [strict_flat_function_tool("flat_fixture", schema)]}, "invalid_function_parameters", "tools.0.parameters"},
      {"nested function", %{"tools" => [strict_nested_function_tool("nested_fixture", schema)]}, "invalid_function_parameters", "tools.0.function.parameters"},
      {"namespace function",
       %{
         "tools" => [
           %{
             "type" => "namespace",
             "name" => "namespace_fixture",
             "description" => "Synthetic namespace",
             "tools" => [strict_flat_function_tool("child_fixture", schema)]
           }
         ]
       }, "invalid_function_parameters", "tools.0.tools.0.parameters"}
    ]
  end
end
