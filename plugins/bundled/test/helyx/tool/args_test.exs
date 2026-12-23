defmodule Helyx.Tool.ArgsTest do
  # Validates tool args against `parameters/0` schemas (`Helyx.Tool.Args`):
  # types, bounds, null-as-absent/defaults, additionalProperties, and schema errors.
  use ExUnit.Case, async: true

  alias Helyx.Tool.Args

  defp t(type, opts \\ %{}), do: Map.put(opts, "type", type)

  defp schema(properties, required \\ []),
    do: %{"type" => "object", "properties" => properties, "required" => required}

  defp check_cases(schema, cases) do
    for {input, expected} <- cases do
      assert Args.check(input, schema) == expected, "input: #{inspect(input)}"
    end
  end

  test "checks primitive types, enums, and descriptions" do
    types =
      schema(
        %{
          "text" => t("string", %{"description" => "a file"}),
          "count" => t("integer"),
          "size" => t("number"),
          "on" => t("boolean")
        },
        ~w(text count size on)
      )

    valid = %{"text" => "a", "count" => 1, "size" => 1.5, "on" => false}

    check_cases(types, [
      {valid, {:ok, valid}},
      {%{valid | "text" => 1}, {:error, "text must be a string"}},
      {%{valid | "count" => 1.5}, {:error, "count must be an integer"}},
      {%{valid | "size" => "1"}, {:error, "size must be a number"}},
      {%{valid | "on" => "yes"}, {:error, "on must be true or false"}}
    ])

    enum = schema(%{"disposition" => t("string", %{"enum" => ~w(prompt steer)})})

    check_cases(enum, [
      {%{"disposition" => "steer"}, {:ok, %{"disposition" => "steer"}}},
      {%{"disposition" => "shout"}, {:error, "disposition must be one of prompt, steer"}},
      {%{"disposition" => 1}, {:error, "disposition must be a string"}}
    ])
  end

  test "enforces required, null-as-absent, defaults, and nested object/list defaults" do
    # Missing or nil required fields fail; optional nil is absent so defaults apply.
    check_cases(schema(%{"path" => t("string")}, ["path"]), [
      {%{}, {:error, "path is required"}},
      {%{"path" => nil}, {:error, "path is required"}},
      {%{"path" => "a"}, {:ok, %{"path" => "a"}}}
    ])

    defaults =
      schema(%{
        "offset" => t("integer", %{"minimum" => 1, "default" => 1}),
        "note" => t("string")
      })

    check_cases(defaults, [
      {%{}, {:ok, %{"offset" => 1}}},
      {%{"offset" => nil}, {:ok, %{"offset" => 1}}},
      {%{"note" => nil}, {:ok, %{"offset" => 1}}},
      {%{"offset" => 2, "note" => "a"}, {:ok, %{"offset" => 2, "note" => "a"}}}
    ])

    # Nested objects keep unknown keys by default and report dotted error paths.
    nested = schema(%{"item" => schema(%{"label" => t("string")}, ["label"])})

    check_cases(nested, [
      {%{"item" => %{"label" => "a", "other" => 1}},
       {:ok, %{"item" => %{"label" => "a", "other" => 1}}}},
      {%{"item" => %{}}, {:error, "item.label is required"}},
      {%{"item" => %{"label" => 7}}, {:error, "item.label must be a string"}}
    ])

    # Defaults also fill omitted or nil properties on objects inside a list.
    q_item = schema(%{"multi_select" => t("boolean", %{"default" => false})}, ["question"])
    list_defaults = schema(%{"questions" => t("array", %{"items" => q_item})})
    item = %{"question" => "Which?"}
    filled = %{"questions" => [Map.put(item, "multi_select", false)]}

    check_cases(list_defaults, [
      {%{"questions" => [item]}, {:ok, filled}},
      {%{"questions" => [Map.put(item, "multi_select", nil)]}, {:ok, filled}}
    ])
  end

  test "bounds numbers, byte lengths, and array items" do
    nums =
      schema(%{
        "from" => t("integer", %{"minimum" => 1, "maximum" => 10}),
        "least" => t("integer", %{"minimum" => 1}),
        "most" => t("number", %{"maximum" => 2})
      })

    base = %{"from" => 1, "least" => 1, "most" => 1}

    check_cases(nums, [
      {%{base | "most" => 2}, {:ok, %{base | "most" => 2}}},
      {%{base | "from" => 0}, {:error, "from must be an integer from 1 to 10"}},
      {%{base | "from" => 11}, {:error, "from must be an integer from 1 to 10"}},
      {%{base | "least" => 0}, {:error, "least must be an integer of 1 or more"}},
      {%{base | "most" => 3}, {:error, "most must be a number of 2 or less"}}
    ])

    # minLength/maxLength count UTF-8 bytes ("é" is 2 bytes).
    strings =
      schema(%{
        "text" => t("string", %{"minLength" => 1, "maxLength" => 3}),
        "short" => t("string", %{"maxLength" => 2})
      })

    check_cases(strings, [
      {%{"text" => "é", "short" => ""}, {:ok, %{"text" => "é", "short" => ""}}},
      {%{"text" => "", "short" => ""}, {:error, "text must be a string of 1 to 3 bytes"}},
      {%{"text" => "éé", "short" => ""}, {:error, "text must be a string of 1 to 3 bytes"}},
      {%{"text" => "a", "short" => "abc"}, {:error, "short must be a string of at most 2 bytes"}}
    ])

    arrays =
      schema(%{"ids" => t("array", %{"items" => t("string"), "minItems" => 1, "maxItems" => 2})})

    check_cases(arrays, [
      {%{"ids" => ["a", "b"]}, {:ok, %{"ids" => ["a", "b"]}}},
      {%{"ids" => []}, {:error, "ids must be a list of 1 to 2 items"}},
      {%{"ids" => ["a", "b", "c"]}, {:error, "ids must be a list of 1 to 2 items"}},
      {%{"ids" => ["a", 2]}, {:error, "ids[1] must be a string"}},
      {%{"ids" => "a"}, {:error, "ids must be a list"}}
    ])
  end

  test "handles additionalProperties false, true, and sorted unknown-key errors" do
    strict_item = Map.put(schema(%{"label" => t("string")}), "additionalProperties", false)

    check_cases(schema(%{"item" => strict_item}), [
      {%{"item" => %{"label" => "a"}}, {:ok, %{"item" => %{"label" => "a"}}}},
      {%{"item" => %{"label" => "a", "other" => 1}}, {:error, "item.other is not an argument"}}
    ])

    path_schema = schema(%{"path" => t("string")})
    open = Map.put(path_schema, "additionalProperties", true)
    strict_root = Map.put(path_schema, "additionalProperties", false)

    assert Args.check(%{"path" => "a", "extra" => 1}, open) ==
             {:ok, %{"path" => "a", "extra" => 1}}

    # First unknown key in sorted order is reported.
    assert Args.check(%{"path" => "a", "b" => 1, "c" => 2}, strict_root) ==
             {:error, "b is not an argument"}
  end

  test "raises ArgumentError on invalid schema keywords, types, or mismatched constraints" do
    cases = [
      {%{}, Map.put(schema(%{}), "additionalProperties", "no"),
       ~r/"additionalProperties" takes true or false/},
      {%{"path" => "a"}, schema(%{"path" => t("string", %{"additionalProperties" => false})}),
       ~r/"additionalProperties" does not fit the type "string"/},
      {%{"path" => "a"}, schema(%{"path" => t("string", %{"pattern" => "^a"})}),
       ~r/unknown schema keyword "pattern" at path/},
      {%{}, schema(%{"at" => t("date")}), ~r/unknown schema type "date"/},
      {%{}, schema(%{"at" => t("string", %{"minimum" => 1})}),
       ~r/"minimum" does not fit the type "string"/}
    ]

    for {input, bad_schema, pattern} <- cases do
      assert_raise ArgumentError, pattern, fn -> Args.check(input, bad_schema) end
    end
  end
end
