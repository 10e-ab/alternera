defmodule ReactiveProxy.ExportImport.Format do
  @moduledoc """
  Export format versioning.

  Manages format version constants and provides migration functions
  to upgrade older format versions to the current version.

  ## Versions

    * 1 — pipelines, tests and settings.
    * 2 — a Script step reads `req.body` / `res.body` and
      `req.content_type` / `res.content_type`; the bare `body` and
      `content_type` globals are gone (`Plugins.Script.Lua`). A version 1
      document's scripts that name either get the first line the database
      migration gives stored ones
      (`local body, content_type = req.body, req.content_type`, `res.` on a
      response step), so they import running as they were exported.
  """

  @current_version 2

  # A name `body` or `content_type` not preceded by a dot nor part of a
  # longer name: what the old globals were read as.
  @bare_global ~r/(^|[^.\w])(body|content_type)(?!\w)/
  @binding_line ~r/\Alocal body, content_type = (req|res)\.body, (req|res)\.content_type\n/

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

  def migrate(data, 1), do: data |> bind_script_globals() |> migrate(2)

  def migrate(_data, version) when not is_integer(version) or version < 1 do
    {:error, "Invalid format version: #{inspect(version)}"}
  end

  def migrate(_data, version) when version > @current_version do
    {:error,
     "Unsupported format version #{version}. This system supports up to version #{@current_version}. Please upgrade."}
  end

  # Version 1 → 2, on the importer's parsed document (`:pipelines`, each
  # with string-keyed `"steps"`) or on a single pipeline's map.
  defp bind_script_globals(%{pipelines: pipelines} = data) when is_list(pipelines),
    do: %{data | pipelines: Enum.map(pipelines, &bind_pipeline/1)}

  defp bind_script_globals(data), do: data

  defp bind_pipeline(%{"steps" => steps} = pipeline) when is_list(steps),
    do: %{pipeline | "steps" => Enum.map(steps, &bind_step/1)}

  defp bind_pipeline(pipeline), do: pipeline

  defp bind_step(%{"plugin" => "script", "settings" => %{"source" => source} = settings} = step)
       when is_binary(source) do
    if Regex.match?(@bare_global, source) and not Regex.match?(@binding_line, source) do
      side = if settings["direction"] == "request", do: "req", else: "res"
      line = "local body, content_type = #{side}.body, #{side}.content_type\n"
      %{step | "settings" => %{settings | "source" => line <> source}}
    else
      step
    end
  end

  defp bind_step(step), do: step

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
