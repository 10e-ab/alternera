defmodule AlterneraProxyWeb.Components.HttpMethodSelect do
  @moduledoc """
  A select of HTTP methods, styled as every other control (`alternera-input`).

  The method list and its `selected` logic were written out by hand in the
  test editor, the pipeline test form and the assertion builder. The
  default list is the five a request is usually made with; `methods` gives
  another one, and `prompt` adds an empty first option.
  """
  use Phoenix.Component

  @methods ~w(GET POST PUT PATCH DELETE)

  @doc """
  A method select.

  ## Examples

      <.http_method_select id="test_method" name="test_method" value={@method} />
  """
  attr :value, :string, default: nil, doc: "the selected method"
  attr :methods, :list, default: @methods
  attr :prompt, :string, default: nil, doc: "an empty first option's label"
  attr :class, :any, default: "alternera-input w-full", doc: "the select's classes"
  attr :rest, :global, include: ~w(name form disabled required)

  def http_method_select(assigns) do
    ~H"""
    <select class={@class} {@rest}>
      <option :if={@prompt} value="" selected={@value in [nil, ""]}>{@prompt}</option>
      <option :for={method <- @methods} value={method} selected={method == @value}>
        {method}
      </option>
    </select>
    """
  end
end
