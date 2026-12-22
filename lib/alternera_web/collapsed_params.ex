defmodule AlterneraWeb.CollapsedParams do
  @moduledoc """
  A list page's collapsed panels in its address, as Pipelines and Tests
  keep theirs: `?<page>_filters_collapsed=true` while a panel is collapsed,
  and no parameter while it is open. A reload, a shared link or Back opens
  the page as it was left.

  A page names its panels once, as `{assign, parameter}` pairs:

      @collapsed [filters_collapsed: "systems_filters_collapsed"]

  and then

    * reads them in `handle_params/3` with `assign_from/4`, which also keeps
      the address the toggle patches;
    * flips one with `toggle/3`: a patch of the current address with only
      that parameter changed, replacing the history entry as Pipelines does;
    * keeps them in its own URL builder with `query/2`, so a filter change
      or Clear does not open a collapsed panel again.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_patch: 2]

  @type pairs :: [{atom(), String.t()}]

  @doc "Assigns each panel's state from `params`, and the address `toggle/3` patches."
  @spec assign_from(Phoenix.LiveView.Socket.t(), map(), String.t(), pairs()) ::
          Phoenix.LiveView.Socket.t()
  def assign_from(socket, params, uri, pairs) do
    socket
    |> assign(:collapsed_params_uri, uri)
    |> assign(for {key, param} <- pairs, do: {key, params[param] == "true"})
  end

  @doc "The parameters of the panels collapsed in `assigns`, to merge into a page's query."
  @spec query(map(), pairs()) :: %{String.t() => String.t()}
  def query(assigns, pairs) do
    for {key, param} <- pairs, Map.get(assigns, key) == true, into: %{}, do: {param, "true"}
  end

  @doc "Patches the current address with the panel under `key` flipped."
  @spec toggle(Phoenix.LiveView.Socket.t(), atom(), String.t()) :: Phoenix.LiveView.Socket.t()
  def toggle(socket, key, param) do
    %URI{path: path, query: query} = URI.parse(socket.assigns.collapsed_params_uri)
    params = URI.decode_query(query || "")

    params =
      if socket.assigns[key],
        do: Map.delete(params, param),
        else: Map.put(params, param, "true")

    to = if params == %{}, do: path, else: path <> "?" <> URI.encode_query(params)
    push_patch(socket, to: to, replace: true)
  end
end
