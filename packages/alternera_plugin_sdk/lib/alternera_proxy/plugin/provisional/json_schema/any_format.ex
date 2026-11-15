defmodule AlterneraProxy.Plugin.Provisional.JsonSchema.AnyFormat do
  @moduledoc """
  The last of `Provisional.JsonSchema`'s format validators: it claims every
  `format` the ones before it do not know and checks nothing, so an unknown
  format is ignored, as `JsonXema` ignored it, instead of refusing the
  schema (`JSV` refuses a format no validator claims).

  `JSV` asks `format in supported_formats()`, so this answers a struct whose
  `Enumerable.member?/2` is always true (`any_format/enumerable.ex`). Should
  `JSV` ask another way, `Provisional.JsonSchema` builds the schema with
  formats as annotations instead of refusing it.
  """

  @behaviour JSV.FormatValidator

  defstruct []

  @impl true
  def supported_formats, do: %__MODULE__{}

  @impl true
  def applies_to_type?(_format, _data), do: false

  @impl true
  def validate_cast(_format, data), do: {:ok, data}
end
