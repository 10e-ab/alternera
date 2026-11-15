defmodule AlterneraProxy.Pipelines.VariableReaders do
  @moduledoc """
  What reads a tenant's variables outside a step's run: the installed
  plugins' own readers (`c:AlterneraProxy.Plugin.variable_readers/1`, a
  plugin host's entry, say), for the Variables page, and the call that
  tells those plugins the variables changed
  (`c:AlterneraProxy.Plugin.variables_changed/1`).
  """

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Plugin

  @type reader :: %{label: String.t(), variables: [String.t()]}

  @doc "Every installed plugin's readers of the tenant's variables, by label."
  @spec for_tenant(String.t() | nil) :: [reader()]
  def for_tenant(nil), do: []

  def for_tenant(tenant_id) do
    PluginRegistry.all()
    |> Enum.flat_map(&Plugin.variable_readers(&1, tenant_id))
    |> Enum.sort_by(& &1.label)
  end

  @doc """
  The readers of the variable as the page names it: `key`, secret or not
  (`secret.KEY` for a secret, as a template writes it).
  """
  @spec of([reader()], String.t(), boolean()) :: [String.t()]
  def of(readers, key, secret?) do
    name = if secret?, do: "secret." <> key, else: key
    for %{label: label, variables: names} <- readers, name in names, do: label
  end

  @doc """
  The names readers list that the tenant does not define, each with its
  readers: `[{name, labels}]`, sorted by name. `defined` is the names the
  tenant defines, as a template writes them.
  """
  @spec missing([reader()], MapSet.t(String.t())) :: [{String.t(), [String.t()]}]
  def missing(readers, defined) do
    readers
    |> Enum.flat_map(fn %{label: label, variables: names} ->
      for name <- names, not MapSet.member?(defined, name), do: {name, label}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
  end

  @doc "Tells every installed plugin the tenant's variables changed."
  @spec changed(String.t()) :: :ok
  def changed(tenant_id) do
    Enum.each(PluginRegistry.all(), &Plugin.variables_changed(&1, tenant_id))
  end
end
