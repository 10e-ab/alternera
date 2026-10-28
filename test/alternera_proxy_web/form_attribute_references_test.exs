defmodule AlterneraProxyWeb.FormAttributeReferencesTest do
  @moduledoc """
  Every literal `form="…"` on a button or input names a form that exists.

  A modal's submit button sits in its `:actions`, outside the `<form>` in the
  body, and reaches it through HTML's `form` attribute. A mistyped id fails
  silently in the browser: the click submits nothing and logs nothing. This
  scans the templates for the references and the literal form ids they need.
  Dynamic `form={…}` references are not checked.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../../lib/alternera_proxy_web", __DIR__)

  @reference ~r/<(?:button|\.alternera_button|input)\b[^>]*?\sform="([^"]+)"/s
  @form_id ~r/<(?:form|\.form)\b[^>]*?\sid="([^"]+)"/s

  test "each form= reference names a form id declared in a template" do
    sources =
      Path.wildcard(Path.join(@root, "**/*.{ex,heex}"))
      |> Map.new(&{Path.relative_to(&1, @root), File.read!(&1)})

    ids =
      sources
      |> Map.values()
      |> Enum.flat_map(&Regex.scan(@form_id, &1, capture: :all_but_first))
      |> MapSet.new(&hd/1)

    references =
      for {path, source} <- sources,
          [form] <- Regex.scan(@reference, source, capture: :all_but_first),
          do: {path, form}

    assert references != [], "found no form= references; did the scan break?"

    dangling = Enum.reject(references, fn {_path, form} -> form in ids end)

    assert dangling == [],
           "form= names a form id no template declares: #{inspect(dangling)}"
  end
end
