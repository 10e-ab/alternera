defmodule AlterneraProxy.PluginHosts.Definition do
  @moduledoc """
  A document of operations written in a step, not read from a host's files
  (a Camel step's routes "written here"), and how it reaches the host's
  members: by content, so the proxy keeps no member, restart or release in
  step with what it holds.

  Its identity is its hash: the tenant, the text and the values it reads,
  so two tenants, two revisions and an unsaved draft are three documents,
  and a changed value is a new one. A call names the hash; a member that
  does not hold it answers `unknown_definition`, and the caller sends the
  document in a `define` frame (`Host.define/3`) to that member and calls
  again, once (`PluginHosts.Pool`, `PluginHosts.HttpCall`). A member that
  restarted, or a reload that removed what it held, learns it on the next
  call that needs it.

  Only a kind that takes definitions (`c:PluginHosts.Kind.definitions?/0`)
  and a host whose entry has `written_routes` accept one
  (`PluginHosts.written_routes?/2`).
  """

  @enforce_keys [:hash, :tenant, :text, :values]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          hash: String.t(),
          tenant: String.t(),
          text: String.t(),
          values: %{String.t() => String.t()}
        }

  @doc """
  The document `text` of `tenant`, reading `values` (a name, or
  `secret.NAME`, to its text), with its hash: 32 lower-case hex digits of
  the SHA-256 of all three.
  """
  @spec new(String.t() | nil, String.t(), %{String.t() => String.t()}) :: t()
  def new(tenant, text, values \\ %{}) when is_binary(text) and is_map(values) do
    tenant = tenant || ""

    digest =
      :crypto.hash(
        :sha256,
        JSON.encode!([tenant, text, values |> Enum.sort() |> Enum.map(&Tuple.to_list/1)])
      )

    %__MODULE__{
      hash: digest |> Base.encode16(case: :lower) |> binary_part(0, 32),
      tenant: tenant,
      text: text,
      values: values
    }
  end

  @doc "The `define` frame's payload."
  @spec frame(t()) :: map()
  def frame(%__MODULE__{} = definition) do
    %{
      "definition" => definition.hash,
      "tenant" => definition.tenant,
      "text" => definition.text,
      "values" => definition.values
    }
  end

  @doc "Whether a call's error says the member does not hold the definition it named."
  def unknown?({:op_failed, "unknown_definition", _message, _details}), do: true
  def unknown?(_reason), do: false
end
