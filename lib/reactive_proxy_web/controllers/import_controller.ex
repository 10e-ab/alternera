defmodule ReactiveProxyWeb.ImportController do
  use ReactiveProxyWeb, :controller

  require Logger

  alias ReactiveProxy.ExportImport.Importer

  @doc "Validate an import file and return a preview."
  def validate(conn, %{"tenant_id" => tenant_id} = params) do
    case read_upload(params) do
      {:ok, data} ->
        case Importer.validate(data, tenant_id, actor: conn.assigns[:current_user]) do
          {:ok, %{valid: true} = preview} ->
            json(conn, %{data: preview})

          # The preview is still returned so the caller sees what is wrong.
          {:ok, preview} ->
            conn |> put_status(422) |> json(%{data: preview})

          {:error, errors} ->
            conn |> put_status(422) |> json(%{errors: errors})
        end

      {:error, reason} ->
        conn |> put_status(400) |> json(%{error: reason})
    end
  end

  @doc """
  Apply an import with the specified mode (`create_only` when omitted; an
  unrecognised `import_mode` is a 400).

  `import_mode` decides what happens to a test or rule the file matches (by
  exported id, then by name); a record the tenant does not have yet is
  created in every mode:

  - `create_only` — matching records are skipped.
  - `update_existing` — the file is merged into matching records: only the
    fields the file states are written, everything else keeps its current
    value.
  - `overwrite_all` — matching records are replaced by the file's version: a
    field the file does not state is reset to its default or cleared, bodies
    and probe settings included.

  `include_tests`, `include_rules` and `include_settings` (`true`/`false`,
  each defaulting to `true`) pick which parts of the file are applied. The
  default applies whatever the file contains — a tests-only archive carries
  no `settings.yaml`, so it changes no tenant setting either way.
  """
  def apply_import(conn, %{"tenant_id" => tenant_id} = params) do
    with {:ok, mode} <- parse_mode(Map.get(params, "import_mode", "create_only")),
         {:ok, data} <- read_upload(params),
         {:ok, includes} <- include_opts(params) do
      opts = [actor: conn.assigns[:current_user]] ++ includes

      case Importer.apply_import(data, tenant_id, mode, opts) do
        {:ok, results} ->
          json(conn, %{data: %{results: results, errors: []}})

        {:error, errors} ->
          conn |> put_status(422) |> json(%{errors: errors})
      end
    else
      {:error, reason} ->
        conn |> put_status(400) |> json(%{error: reason})
    end
  end

  @modes %{
    "create_only" => :create_only,
    "update_existing" => :update_existing,
    "overwrite_all" => :overwrite_all
  }

  defp parse_mode(mode_str) do
    case Map.fetch(@modes, mode_str) do
      {:ok, mode} ->
        {:ok, mode}

      :error ->
        {:error,
         "Unknown import_mode #{inspect(mode_str)}: expected create_only, update_existing or overwrite_all"}
    end
  end

  @include_params [
    {"include_tests", :include_tests},
    {"include_rules", :include_rules},
    {"include_settings", :include_settings}
  ]

  # Absent means yes: the endpoint applies what the file contains, which is
  # where the import page's Include row starts too. Anything but a boolean
  # (or its string form, for multipart) is a 400 rather than a guess.
  defp include_opts(params) do
    Enum.reduce_while(@include_params, {:ok, []}, fn {param, key}, {:ok, acc} ->
      case Map.get(params, param, true) do
        value when value in [true, "true"] ->
          {:cont, {:ok, [{key, true} | acc]}}

        value when value in [false, "false"] ->
          {:cont, {:ok, [{key, false} | acc]}}

        other ->
          {:halt, {:error, "Invalid #{param}: expected true or false, got #{inspect(other)}"}}
      end
    end)
  end

  defp read_upload(%{"file" => %Plug.Upload{} = upload}) do
    # Use Erlang :file module to read Plug.Upload temp path
    case :file.read_file(upload.path) do
      {:ok, data} -> {:ok, data}
      {:error, reason} -> {:error, "Failed to read uploaded file: #{inspect(reason)}"}
    end
  end

  defp read_upload(%{"data" => data}) when is_binary(data), do: {:ok, data}

  defp read_upload(_), do: {:error, "No file provided. Send as multipart 'file' or JSON 'data'."}
end
