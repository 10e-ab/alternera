defmodule AlterneraProxy.Pipelines.ApiDefinitions.SourceTextTest do
  @moduledoc """
  The import's split and Download's merge made on the text: each schema
  keeps its lines and comments, references are rewritten in place, the
  merge puts the texts back, and a part that cannot be cut as written is
  written from its map and named.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.{OpenApi, SourceText}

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
end
