defmodule AlterneraProxy.Pipelines.ApiDefinitions.SourceTextTest do
  @moduledoc """
  The import's split and Download's merge made on the text: each schema
  keeps its lines and comments, references are rewritten in place, the
  merge puts the texts back, and a part that cannot be cut as written is
  written from its map and named.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.{Examples, OpenApi, SourceText}
  alias AlterneraProxy.Pipelines.YamlSource

  @file_text """
  # The pet store
  openapi: 3.1.0
  info:
    title: Pets   # the title
    version: "1"
  paths:
    /pets/{id}:
      get:
        responses:
          "200":
            description: ok
            content:
              application/json:
                schema:
                  $ref: "#/components/schemas/Pet"
  components:
    schemas:
      # A pet
      Pet:
        type: object   # always
        properties:
          owner:
            $ref: '#/components/schemas/Owner'

      Owner:
        type: object
    securitySchemes:
      key:
        type: apiKey
        in: header
        name: X-Key
  """

  defp split(text) do
    {:ok, parsed} = OpenApi.parse(text)
    maps = parsed |> OpenApi.to_31() |> OpenApi.split("pets")
    {maps, SourceText.split(text, "pets", maps)}
  end

  test "each schema keeps its lines and comments; the document the rest" do
    {_maps, result} = split(@file_text)

    assert result.rewritten == []

    assert result.schemas["pets/Pet"] == """
           # A pet
           type: object   # always
           properties:
             owner:
               $ref: 'registry:pets/Owner'
           """

    assert result.schemas["pets/Owner"] == "type: object\n"
    assert result.document =~ "# The pet store\n"
    assert result.document =~ "title: Pets   # the title"
    assert result.document =~ ~s($ref: "registry:pets/Pet")
    refute result.document =~ "schemas:"
    assert result.document =~ "securitySchemes:"
  end

  test "the merge puts the texts back under components.schemas" do
    {{document, schemas}, result} = split(@file_text)

    sources =
      Map.new(result.schemas, fn {name, text} ->
        {name, %{source: text, body: schemas[name]}}
      end)

    {text, []} = SourceText.merge(result.document, document, "pets", sources)

    assert text =~ "      # A pet\n      type: object   # always\n"
    assert text =~ ~s($ref: "#/components/schemas/Pet")
    assert text =~ "$ref: '#/components/schemas/Owner'"

    {expected, []} = OpenApi.merge(document, "pets", &Map.fetch(schemas, &1))
    assert YamlElixir.read_from_string!(text) == expected
  end

  test "a schema's own pointers take its component's path in the merge, and lose it in the split" do
    text = """
    openapi: 3.1.0
    info:
      title: Pets
      version: "1"
    paths:
      /pets:
        get:
          responses:
            "200":
              description: ok
              content:
                application/json:
                  schema:
                    $ref: "#/components/schemas/Pet"
    components:
      schemas:
        Owner:
          type: object
          properties:
            id:
              type: integer
        Pet:
          type: object
          $defs:
            Tag:
              type: string
          properties:
            tag:
              $ref: '#/$defs/Tag'
            parent:
              $ref: "#"
            owner:
              $ref: '#/components/schemas/Owner'
            owner_id:
              $ref: '#/components/schemas/Owner/properties/id'
    """

    {{document, schemas}, result} = split(text)

    assert schemas["pets/Pet"]["properties"]["tag"]["$ref"] == "#/$defs/Tag"

    sources =
      Map.new(result.schemas, fn {name, source} ->
        {name, %{source: source, body: schemas[name]}}
      end)

    {merged_text, []} = SourceText.merge(result.document, document, "pets", sources)

    assert merged_text =~ "$ref: '#/components/schemas/Pet/$defs/Tag'"
    assert merged_text =~ ~s($ref: "#/components/schemas/Pet")
    # A pointer into another component is read from the root as written.
    assert merged_text =~ "$ref: '#/components/schemas/Owner/properties/id'"

    {expected, []} = OpenApi.merge(document, "pets", &Map.fetch(schemas, &1))
    assert YamlElixir.read_from_string!(merged_text) == expected

    # Downloaded and imported again: the schema's own pointers come back.
    {_document, again} = OpenApi.split(expected, "pets")
    assert again["pets/Pet"] == schemas["pets/Pet"]
  end

  test "a schema with an embedded $id keeps its pointers as written" do
    body = %{
      "$defs" => %{"Tag" => %{"$id" => "https://example.test/tag", "type" => "string"}},
      "properties" => %{"tag" => %{"$ref" => "#/$defs/Tag"}}
    }

    assert OpenApi.own_ref_prefix(body, "Pet") == nil
    assert OpenApi.own_ref_prefix(Map.put(body, "$id", "x"), "Pet") == nil

    assert OpenApi.own_ref_prefix(%{"type" => "object"}, "a/b~c") ==
             "#/components/schemas/a~1b~0c"

    # A property named `$id` is a name, not an embedded resource.
    named = %{"properties" => %{"$id" => %{"type" => "string"}}}
    assert OpenApi.own_ref_prefix(named, "Pet") == "#/components/schemas/Pet"

    document = %{
      "openapi" => "3.1.0",
      "components" => %{"schemas" => %{"Pet" => %{"$ref" => "registry:pets/Pet"}}}
    }

    {merged, []} = OpenApi.merge(document, "pets", &Map.fetch(%{"pets/Pet" => body}, &1))
    assert merged["components"]["schemas"]["Pet"]["properties"]["tag"]["$ref"] == "#/$defs/Tag"
  end

  test "a schema in flow style or a shared anchor is written from its map" do
    text = """
    openapi: 3.1.0
    info: {title: T, version: '1'}
    paths: {}
    components:
      schemas:
        Id: {type: string}
        A: &shared
          type: object
        B: *shared
    """

    {{_document, schemas}, result} = split(text)

    assert result.rewritten == ["pets/A", "pets/B", "pets/Id"]
    assert result.schemas["pets/Id"] == "type: string\n"
    assert YamlElixir.read_from_string!(result.schemas["pets/B"]) == schemas["pets/B"]
    assert result.document == "openapi: 3.1.0\ninfo: {title: T, version: '1'}\npaths: {}\n"
  end

  test "a JSON file is cut as YAML in its key order; a 3.0 schema converted is rewritten" do
    json = ~s({"openapi": "3.0.3", "info": {"title": "T", "version": "1"}, "paths": {},
      "components": {"schemas": {"Note": {"type": "string", "nullable": true},
        "Line": {"type": "object", "required": ["sku"]}}}})

    {_maps, result} = split(json)

    assert result.rewritten == ["pets/Note"]
    assert result.document =~ "openapi: 3.1.0\ninfo:\n"
    assert result.schemas["pets/Line"] == "type: object\nrequired:\n  - sku\n"
  end

  test "a $ref quoted in a block scalar's prose or a comment is left as written" do
    text = """
    openapi: 3.1.0
    info: {title: T, version: '1'}
    paths:
      /pet:
        get:
          responses:
            "200":
              description: ok
              content:
                application/json:
                  schema:
                    $ref: '#/components/schemas/Pet'
    components:
      schemas:
        Pet:
          # Points at $ref: '#/components/schemas/Owner'
          description: |
            Refer to it as
            $ref: '#/components/schemas/Owner'
          properties:
            owner:
              $ref: '#/components/schemas/Owner'
        Owner:
          type: object
    """

    {{document, schemas}, result} = split(text)

    assert result.rewritten == []

    assert result.schemas["pets/Pet"] == """
           # Points at $ref: '#/components/schemas/Owner'
           description: |
             Refer to it as
             $ref: '#/components/schemas/Owner'
           properties:
             owner:
               $ref: 'registry:pets/Owner'
           """

    # And back: the prose stays, the reference becomes a component again.
    sources =
      Map.new(result.schemas, fn {name, source} ->
        {name, %{source: source, body: schemas[name]}}
      end)

    {merged, []} = SourceText.merge(result.document, document, "pets", sources)
    assert merged =~ "# Points at $ref: '#/components/schemas/Owner'"
    {expected, []} = OpenApi.merge(document, "pets", &Map.fetch(schemas, &1))
    assert YamlElixir.read_from_string!(merged) == expected
  end

  describe "add_operations/3" do
    @doc_text """
    openapi: 3.1.0
    info:
      title: Orders
      version: "1"
    paths:
      # Orders, one by one.
      /orders/{id}:
        get:
          responses:
            default:
              description: An order   # as stored
    """

    @operation %{"operationId" => "Op", "responses" => %{"default" => %{"description" => "ok"}}}

    defp read!(text) do
      {:ok, map, _text} = YamlSource.read(text)
      map
    end

    test "a method under a path the document has, and a new path, keep the rest as written" do
      document = read!(@doc_text)

      text =
        SourceText.add_operations(@doc_text, document, [
          {"/orders/{id}", "put", @operation},
          {"/orders", "post", @operation}
        ])

      assert text =~ "  # Orders, one by one.\n"
      assert text =~ "description: An order   # as stored\n"
      assert String.starts_with?(text, "openapi: 3.1.0\ninfo:\n")

      paths = read!(text)["paths"]
      assert paths["/orders/{id}"]["put"] == @operation
      assert Map.keys(paths["/orders/{id}"]) |> Enum.sort() == ["get", "put"]
      assert paths["/orders"]["post"] == @operation

      # The new method sits under its path, the new path at the end of paths.
      lines = String.split(text, "\n")

      assert Enum.find_index(lines, &(&1 == "    put:")) >
               Enum.find_index(lines, &(&1 == "    get:"))

      assert List.last(Enum.reject(lines, &(&1 == ""))) =~ "description: ok"
    end

    test "an empty paths: {} opens into a block; a document without paths gets one" do
      empty = "openapi: 3.1.0\ninfo:\n  title: T\n  version: '1'\npaths: {}  # none yet\n"

      text = SourceText.add_operations(empty, read!(empty), [{"/a", "get", @operation}])
      assert read!(text)["paths"] == %{"/a" => %{"get" => @operation}}
      refute text =~ "{}"

      bare = "openapi: 3.1.0\ninfo:\n  title: T\n  version: '1'\n"
      text = SourceText.add_operations(bare, read!(bare), [{"/a", "get", @operation}])
      assert read!(text)["paths"] == %{"/a" => %{"get" => @operation}}
      assert text =~ "version: '1'\npaths:\n"
    end

    test "paths it cannot write into as text are written from the map" do
      flow =
        "openapi: 3.1.0\ninfo: {title: T, version: '1'}\npaths: {/b: {get: {responses: {}}}}\n"

      text = SourceText.add_operations(flow, read!(flow), [{"/a", "get", @operation}])
      paths = read!(text)["paths"]
      assert paths["/a"]["get"] == @operation
      assert paths["/b"] == %{"get" => %{"responses" => %{}}}
    end
  end

  describe "put_examples/4 writes an operation's examples in their order" do
    @orders """
    openapi: 3.1.0
    info:
      title: Orders
      version: "1"
    paths:
      /orders:
        # Lists the orders.
        get:
          parameters:
            - name: status
              in: query
              schema:
                type: string
          responses:
            "200":
              description: ok
              headers:
                X-Total:
                  schema:
                    type: integer
              content:
                application/json:
                  schema:
                    type: array
        post:
          parameters:
            - name: status
              in: query
              schema:
                type: string
          requestBody:
            content:
              application/json:
                schema:
                  type: object
          responses:
            "200":
              description: ok
              headers:
                X-Total:
                  schema:
                    type: integer
              content:
                application/json:
                  schema:
                    type: array
    """

    @scenario %{
      "request" => %{"query" => %{"status" => "open"}},
      "responses" => [
        %{
          "status" => "200",
          "mediaType" => "application/json",
          "value" => [],
          "headers" => %{"X-Total" => 1}
        }
      ]
    }
    @with_body put_in(@scenario, ["request", "body"], %{
                 "mediaType" => "application/json",
                 "value" => %{}
               })

    # As `ApiExamples.stored/2` lists them: by operation, then position.
    # POST has OK first, against its keys' order; GET the same keys the
    # other way round.
    @examples [
      %{operation: "GET /orders", key: "Down", body: @scenario},
      %{operation: "GET /orders", key: "OK", body: @scenario},
      %{operation: "POST /orders", key: "OK", body: @with_body},
      %{operation: "POST /orders", key: "Down", body: @with_body}
    ]

    # The keys under each `examples:` of `text`, in the order written.
    defp example_keys(text) do
      lines = String.split(text, "\n")
      leading = &(byte_size(&1) - byte_size(String.trim_leading(&1)))

      for {line, index} <- Enum.with_index(lines),
          [_all, pad] <- [Regex.run(~r/\A(\s*)examples:\s*\z/, line)] do
        indent = String.length(pad)

        lines
        |> Enum.drop(index + 1)
        |> Enum.take_while(&(String.trim(&1) == "" or leading.(&1) > indent))
        |> Enum.filter(&(leading.(&1) == indent + 2))
        |> Enum.map(&(&1 |> String.trim() |> String.trim_trailing(":")))
      end
    end

    defp written(text) do
      document = read!(text)
      {expanded, []} = Examples.expand(document, @examples)
      order = Examples.order(expanded, @examples)
      {out, rewritten?} = SourceText.put_examples(text, document, expanded, order)
      assert read!(out) == expanded
      [get, post] = String.split(out, "    post:\n")
      {example_keys(get), example_keys(post), out, rewritten?}
    end

    test "in the blocks written into the text, each operation its own" do
      {get, post, out, rewritten?} = written(@orders)

      refute rewritten?
      assert out =~ "# Lists the orders."
      # The parameter, the response header and the response.
      assert get == List.duplicate(~w(Down OK), 3)
      # Those and the request body.
      assert post == List.duplicate(~w(OK Down), 4)
    end

    test "without an order the keys are alphabetical" do
      document = read!(@orders)
      {expanded, []} = Examples.expand(document, @examples)
      {out, false} = SourceText.put_examples(@orders, document, expanded)

      assert example_keys(out) == List.duplicate(~w(Down OK), 7)
    end

    test "in a text written from the map, when a shared parameter is copied in" do
      shared =
        @orders
        |> String.replace(
          """
                  - name: status
                    in: query
                    schema:
                      type: string
          """,
          "        - $ref: '#/components/parameters/Status'\n"
        )
        |> Kernel.<>("""
        components:
          parameters:
            Status:
              name: status
              in: query
              schema:
                type: string
        """)

      {get, post, out, rewritten?} = written(shared)

      assert rewritten?
      refute out =~ "# Lists the orders."
      assert get == List.duplicate(~w(Down OK), 3)
      assert post == List.duplicate(~w(OK Down), 4)
    end

    test "order/2 names the examples maps of an operation, the keys they hold" do
      document = read!(@orders)

      examples =
        @examples ++
          [
            # No response: only the parameter holds this one.
            %{
              operation: "POST /orders",
              key: "Alone",
              body: %{"request" => %{"query" => %{"status" => "x"}}}
            },
            # Detached: not written, so not ordered.
            %{operation: "GET /gone", key: "OK", body: @scenario}
          ]

      {expanded, [_detached]} = Examples.expand(document, examples)
      order = Examples.order(expanded, examples)

      assert %{"path" => ["paths", "/orders", "post", "parameters", 0, "examples"]} =
               parameter =
               Enum.find(order, &("parameters" in &1["path"] and "post" in &1["path"]))

      assert parameter["keys"] == ~w(OK Down Alone)

      assert %{"keys" => ~w(OK Down)} =
               Enum.find(
                 order,
                 &(&1["path"] ==
                     ~w(paths /orders post requestBody content) ++
                       ["application/json", "examples"])
               )

      assert length(order) == 7

      ordered = Examples.in_order(expanded, order)
      assert Jason.decode!(Jason.encode!(ordered)) == expanded

      assert %Jason.OrderedObject{values: [{"OK", _}, {"Down", _}, {"Alone", _}]} =
               get_in(ordered, ["paths", "/orders", "post", "parameters"])
               |> hd()
               |> Map.fetch!("examples")
    end
  end
end
