defmodule AlterneraProxy.YamlFormatTest do
  @moduledoc "The YAML editors' Format button and `format_yaml` tool (`YamlFormat`)."

  use ExUnit.Case, async: true

  alias AlterneraProxy.YamlFormat

  defp format!(text) do
    assert {:ok, formatted} = YamlFormat.format(text)
    # Formatting a formatted text changes nothing.
    assert {:ok, ^formatted} = YamlFormat.format(formatted)
    formatted
  end

  test "indents two spaces under a parent and a sequence under its key, comments kept" do
    text = """


    openapi:   3.1.0
    info:
        title: Demo   
        # the version
        version: "1.0"
    paths:
        /pets:
            get:
                tags:
                - pets
                -   animals
                parameters:
                    -   name: id
                        in: query



                summary: Pets  # inline comment
        # after the paths
    """

    assert format!(text) == """
           openapi: 3.1.0
           info:
             title: Demo
             # the version
             version: "1.0"
           paths:
             /pets:
               get:
                 tags:
                   - pets
                   - animals
                 parameters:
                   - name: id
                     in: query

                 summary: Pets  # inline comment
             # after the paths
           """
  end

  test "a block scalar moves with its key and keeps its own indentation and trailing spaces" do
    text =
      "a:\n    description: |\n          first  \n            deeper\n          last\n    b: >-\n       folded\n"

    assert format!(text) ==
             "a:\n  description: |\n    first  \n      deeper\n    last\n  b: >-\n    folded\n"
  end

  test "a block scalar with an indentation indicator moves by what its key moved" do
    text = "a:\n    text: |2\n         one\n        two\n"
    assert format!(text) == "a:\n  text: |2\n       one\n      two\n"
  end

  test "flow collections, quoted scalars and plain scalars over several lines move with their key" do
    text = """
    a:
        schema: {type: string,
           format: uuid}
        say: "two
          lines"
        plain: some long
          text
        'quoted key':   x
    """

    assert format!(text) == """
           a:
             schema: {type: string,
                format: uuid}
             say: "two
               lines"
             plain: some long
               text
             'quoted key': x
           """
  end

  test "nested sequences and sequences of mappings" do
    text = "-   - a\n    - b\n-   x: 1\n    y:\n    - 2\n"
    assert format!(text) == "- - a\n  - b\n- x: 1\n  y:\n    - 2\n"
  end

  test "keeps the end of the text as it was" do
    assert format!("a:   1") == "a: 1"
    assert format!("a: |\n  x") == "a: |\n  x"
    assert format!("") == ""
  end

  test "refuses a text that does not read" do
    assert YamlFormat.format("a: [1,\n") == {:error, :invalid}
  end

  test "an anchor or a tag on its own opens the block under it" do
    assert format!("base: &base\n    a: 1\nother:\n    <<: *base\n") ==
             "base: &base\n  a: 1\nother:\n  <<: *base\n"
  end

  test "each error says what happened" do
    for reason <- [:invalid, :changed, :too_large, :failed] do
      assert YamlFormat.message(reason) =~ "left as it is"
    end
  end

  test "a block scalar's blank lines keep the spaces that are its text, and |+ all of them" do
    assert format!("a:\n    s: |\n        x\n          \n        y\n") ==
             "a:\n  s: |\n    x\n      \n    y\n"

    assert format!("a: |+\n  x\n\n\n\nb: 1\n") == "a: |+\n  x\n\n\n\nb: 1\n"
    assert format!("a: |+\n  x\n\n\n") == "a: |+\n  x\n\n\n"
  end

  test "a block scalar keeps the tabs after its indentation" do
    assert format!("a:\n    code: |\n        x:\n        \tcmd\n") ==
             "a:\n  code: |\n    x:\n    \tcmd\n"
  end

  test "a comment written at the end of a block stays with that block" do
    text = "paths:\n    /a:\n        get: x\n        # more to come\n    # after /a\nother: 1\n"

    assert format!(text) ==
             "paths:\n  /a:\n    get: x\n    # more to come\n  # after /a\nother: 1\n"

    # One written deeper than the first line of its block goes with it.
    assert format!("a:\n      # first\n    b: 1\n") == "a:\n  # first\n  b: 1\n"
  end

  test "every document is laid out and checked" do
    text = "a:\n    b: 1\n---\nc:\n    - 1\n--- |\n  text\n--- &root\nd:   2\n"
    assert format!(text) == "a:\n  b: 1\n---\nc:\n  - 1\n--- |\n  text\n--- &root\nd: 2\n"
  end

  test "a text past the limit is refused unread" do
    text = String.duplicate("a: 1\n", div(YamlFormat.max_bytes(), 5) + 1)
    assert YamlFormat.format(text) == {:error, :too_large}
  end
end
