defmodule ReactiveProxy.ExportImport.Format do
  @moduledoc """
  Export format versioning.

  Manages format version constants and provides migration functions
  to upgrade older format versions to the current version.
  """

  @current_version 1

  @doc "Returns the current export format version."
  def current_version, do: @current_version

  @doc "Returns true if the given version is supported (≤ current)."
  def supported?(version) when is_integer(version),
    do: version >= 1 and version <= @current_version

  def supported?(_), do: false

  @doc """
  Migrates data from the given version to the current version.
  Returns `{:ok, data}` or `{:error, reason}`.
  """
  def migrate(data, version) when version == @current_version, do: {:ok, data}

  def migrate(_data, version) when not is_integer(version) or version < 1 do
    {:error, "Invalid format version: #{inspect(version)}"}
  end

  def migrate(_data, version) when version > @current_version do
    {:error,
     "Unsupported format version #{version}. This system supports up to version #{@current_version}. Please upgrade."}
  end

  @doc """
  Validates a format version from parsed YAML data.
  Returns `{:ok, version}` or `{:error, reason}`.
  """
  def validate_version(%{"format_version" => version}) when is_integer(version) do
    if supported?(version) do
      {:ok, version}
    else
      {:error,
       "Unsupported format version #{version}. This system supports up to version #{@current_version}. Please upgrade."}
    end
  end

  def validate_version(%{"format_version" => version}) do
    {:error, "Invalid format_version: expected integer, got #{inspect(version)}"}
  end

  def validate_version(_) do
    {:error, "Missing format_version field"}
  end
end
