defmodule AlterneraProxy.Pipelines.ApiDefinitions.SourceTextTest do
  @moduledoc """
  The import's split and Download's merge made on the text: each schema
  keeps its lines and comments, references are rewritten in place, the
  merge puts the texts back, and a part that cannot be cut as written is
  written from its map and named.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.{OpenApi, SourceText}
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
end
