defmodule Alternera.Testing.Changes.NormalizeEnvironmentSettings do
  @moduledoc """
  Reads an environment's `settings` through `Pipelines.SettingOverrides`,
  the Configuration step's parser, and stores what it read: one entry per
  override, keyed by its name, in today's vocabulary (a legacy spelling is
  stored as the value it stands for), integers and booleans as JSON
  numbers and booleans. A key holding a "use the tenant setting" spelling
  or an empty list is dropped, so the stored map holds only overrides.

  An unknown key or a value the parser cannot read refuses the write,
  naming each.
  """

  use Ash.Resource.Change

  alias Alternera.Pipelines.SettingOverrides

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :settings) do
      {:ok, settings} -> normalize(changeset, settings || %{})
      :error -> changeset
    end
  end

  defp normalize(changeset, settings) do
    case read(settings) do
      {:ok, stored} ->
        Ash.Changeset.force_change_attribute(changeset, :settings, stored)

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :settings, message: message)
    end
  end

  @doc """
  `settings` as an environment stores them, or `{:error, message}` naming
  each unknown key, else each value the parser cannot read.
  """
  @spec read(map()) :: {:ok, %{String.t() => term()}} | {:error, String.t()}
  def read(settings) when is_map(settings) do
    unknown =
      settings |> Map.keys() |> Enum.map(&to_string/1) |> Kernel.--(SettingOverrides.keys())

    case {unknown, SettingOverrides.parse(settings)} do
      {[_ | _], _} ->
        {:error, "unknown setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}

      {[], {_overrides, [_ | _] = invalid}} ->
        {:error,
         "unreadable value(s): " <>
           Enum.map_join(invalid, ", ", &SettingOverrides.describe_invalid/1)}

      {[], {overrides, []}} ->
        {:ok, stored(overrides)}
    end
  end

  @doc "Parsed overrides as an environment stores them."
  @spec stored(SettingOverrides.t()) :: %{String.t() => term()}
  def stored(overrides) do
    Map.new(overrides, fn {key, value} -> {Atom.to_string(key), json(key, value)} end)
  end

  defp json(_key, value) when is_boolean(value) or is_integer(value) or is_list(value),
    do: value

  defp json(key, value), do: SettingOverrides.stored(key, value)
end
