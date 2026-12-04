defmodule Alternera.Resource.Verifiers.PaperTrail do
  @moduledoc """
  Rule 7: the paper trail `use Alternera.Resource` turns on is still on,
  in `:snapshot` mode with a version on destroy and the SDK's version mixin,
  so every version holds the whole record (a restore needs it) and its actor.
  """

  alias Alternera.Resource.Verifiers
  alias AshPaperTrail.Resource.Info, as: PaperTrailInfo
  alias Spark.Dsl.Transformer

  @doc false
  def check(dsl, _identity) do
    on? = AshPaperTrail.Resource in extensions(dsl)

    ok? =
      on? and PaperTrailInfo.change_tracking_mode(dsl) == :snapshot and
        PaperTrailInfo.create_version_on_destroy?(dsl) and
        match?(
          {Alternera.Resource.VersionMixin, :mixin, _},
          PaperTrailInfo.mixin(dsl)
        )

    if ok?,
      do: :ok,
      else:
        {:error,
         Verifiers.message(
           "7 (history)",
           "the paper trail must stay on in :snapshot mode with create_version_on_destroy? true " <>
             "and Alternera.Resource.VersionMixin; use Alternera.Resource sets it"
         )}
  end

  defp extensions(module) when is_atom(module), do: Spark.extensions(module)
  defp extensions(dsl), do: Transformer.get_persisted(dsl, :extensions, [])
end
