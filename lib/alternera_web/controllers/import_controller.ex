defmodule AlterneraWeb.ImportController do
  use AlterneraWeb, :controller

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.ExportImport.Importer

  # The pipeline authenticates the API key but says nothing about WHICH tenant
  # it may act in, and the importer reads and writes the path's tenant with
  # `authorize?: false`. Without this the preview of any tenant was one request
  # away for any key holder, and apply wrote tests into it.
  plug AlterneraWeb.Plugs.AuthorizeTenant

  @doc """
  Validate an import file and return a preview of what `import_mode` would do.

  The preview is mode-specific — `create_only` skips a record the tenant
  already has, `overwrite_all` resets what the file leaves unstated — so pass
  the same `import_mode` you intend to apply. It defaults to `create_only`,
  like `apply_import/2`.

  `leave_out_schemas` and `leave_out_api_definitions` take the names of
  the file's schemas and API definitions not to import, as `apply_import/2`
  does: the preview still lists each, marked `left_out`. The `include_*`
  switches of `apply_import/2` leave a whole group out of the preview as
  they do of the import: it is not checked or counted (the pipelines are
  still listed), so a group the tenant would refuse does not make the
  rest invalid.

  Answers 200 when the file is valid, 422 with the preview when it is not.
  """
  def validate(conn, %{"tenant_id" => tenant_id} = params) do
    with {:ok, mode} <- parse_mode(Map.get(params, "import_mode", "create_only")),
         {:ok, data} <- read_upload(params),
         {:ok, includes} <- include_opts(params),
         {:ok, leave_outs} <- leave_out_opts(params),
         {:ok, secrets} <- secrets_param(params),
         :ok <- may_preview_secrets(conn.assigns[:current_user], tenant_id, secrets) do
      opts =
        [actor: conn.assigns[:current_user], mode: mode, secrets: secrets] ++
          includes ++ leave_outs

      case Importer.validate(data, tenant_id, opts) do
        {:ok, %{valid: true} = preview} ->
          json(conn, %{data: preview})

        # The preview is still returned so the caller sees what is wrong. Only
        # its errors are logged: the diffs can be as large as the file.
        {:ok, preview} ->
          Logger.warning(
            "Import refused for tenant #{tenant_id} (#{conn.request_path}): " <>
              "invalid file: #{inspect(preview.errors)}"
          )

          conn |> put_status(422) |> json(%{data: preview})

        {:error, errors} ->
          refuse(conn, tenant_id, 422, %{errors: errors})
      end
    else
      {:forbidden, reason} ->
        refuse(conn, tenant_id, 403, %{error: reason})

      {:error, reason} ->
        refuse(conn, tenant_id, 400, %{error: reason})
    end
  end

  # The preview (and an apply, whose results count the variable unchanged)
  # reports a secret variable as unchanged when the supplied value equals
  # the stored one, so `secrets` answer "is this the secret?" one guess at
  # a time (`TenantResources` drops them for such an actor too). Only a role that may write the variable gets
  # to ask; a preview without secrets stays open to every role with reach.
  defp may_preview_secrets(_actor, _tenant_id, secrets) when secrets in [nil, %{}], do: :ok

  defp may_preview_secrets(actor, tenant_id, _secrets) do
    if EffectiveRole.one_of?(actor, tenant_id, [
         :tenant_admin,
         :developer
       ]),
       do: :ok,
       else: {:forbidden, "secrets can be supplied by a tenant admin or developer only"}
  end

  @doc """
  Apply an import with the specified mode (`create_only` when omitted; an
  unrecognised `import_mode` is a 400).

  `import_mode` decides what happens to a test or pipeline the file matches (by
  exported id, then by name); a record the tenant does not have yet is
  created in every mode:

  - `create_only` — matching records are skipped.
  - `update_existing` — the file is merged into matching records: only the
    fields the file states are written, everything else keeps its current
    value.
  - `overwrite_all` — matching records are replaced by the file's version: a
    field the file does not state is reset to its default or cleared, bodies
    included.

  `include_tests`, `include_pipelines`, `include_settings`,
  `include_recipes`, `include_schemas` and `include_api_definitions`
  (`true`/`false`, each defaulting to `true`) pick which
  parts of the file are applied. The
  default applies whatever the file contains — a tests-only archive carries
  no `settings.yaml`, so it changes no tenant setting either way.

  `leave_out_schemas` and `leave_out_api_definitions` leave single
  entries out where the include toggles leave out a whole group: each a
  list of the file's schema or API definition names. A multipart upload
  repeats the field (`leave_out_schemas[]`), sends the list as JSON text,
  or sends one name as plain text. Absent or null leaves nothing out; a
  name the file does not hold changes nothing. A pipeline or definition referring to a schema left
  out then needs the tenant to have it.

  `include_environments`, `include_variables`, `include_reverse_sites` and
  `include_clients` (format 17) do the same for those groups,
  `include_resources` (format 18) for the resource packages' records, and
  `include_systems` and `include_dismissed_hosts` (format 19) for the
  systems and the dismissed hosts, `include_usage_plans` and
  `include_trusted_issuers` (format 28) for those, and `include_request_types` and
  `include_work` (format 20) for the intake types and requests.
  `include_alerts` (format 25) does it for the alerts and the Solved
  before entries, and `include_alert_rules` for the alert rules, which
  are written only when the caller is a tenant admin, and
  `include_specs` (format 29) for the specs, which are written only when
  the caller is a tenant admin or a developer. `groups/2` lists them all,
  and an `include_*` name that is none of them is a 400.

  `secrets` holds the values of the file's secret variables, which an
  export never carries: `{"KEY": "value", "staging/KEY": "value"}` (a
  global variable by its key, another by `<environment>/<key>`). The
  preview's `secrets` lists each the file names with `stored` and
  `supplied`. A variable the tenant has keeps its stored value when none
  is sent; a new one without a value fails, listed in the results.

  `variables` fills in the tenant variables the preview's `variables` lists
  as missing, of the other kind, or differing:
  `{"NAME": {"value": "...", "update": "true"}}` (`update` only for a
  differing plain one). An empty value leaves the item; the results'
  `variables_left` says what is still missing.
  """
  def apply_import(conn, %{"tenant_id" => tenant_id} = params) do
    with {:ok, mode} <- parse_mode(Map.get(params, "import_mode", "create_only")),
         {:ok, data} <- read_upload(params),
         {:ok, includes} <- include_opts(params),
         {:ok, leave_outs} <- leave_out_opts(params),
         {:ok, secrets} <- secrets_param(params),
         :ok <- may_preview_secrets(conn.assigns[:current_user], tenant_id, secrets) do
      opts =
        [
          actor: conn.assigns[:current_user],
          variables: variables_param(params),
          secrets: secrets
        ] ++
          includes ++ leave_outs

      case Importer.apply_import(data, tenant_id, mode, opts) do
        {:ok, results} ->
          json(conn, %{data: %{results: results, errors: []}})

        {:error, errors} ->
          refuse(conn, tenant_id, 422, %{errors: errors})
      end
    else
      {:forbidden, reason} ->
        refuse(conn, tenant_id, 403, %{error: reason})

      {:error, reason} ->
        refuse(conn, tenant_id, 400, %{error: reason})
    end
  end

  @doc """
  The groups an import can leave out with `include_<group>=false`, and the
  import modes, so that a client offers what this server takes instead of
  a list of its own.
  """
  def groups(conn, _params) do
    json(conn, %{
      data: %{groups: Importer.groups(), modes: [:create_only, :update_existing, :overwrite_all]}
    })
  end

  # A refused import left no trace at all: neither the controller nor
  # `Importer.parse_input/1` logged, so an unparsable or unrecognised upload
  # was invisible to whoever went looking in `logs/error.log` afterwards.
  defp refuse(conn, tenant_id, status, body) do
    Logger.warning(
      "Import refused for tenant #{tenant_id} (#{conn.request_path}): #{inspect(body)}"
    )

    conn |> put_status(status) |> json(body)
  end

  defp variables_param(%{"variables" => %{} = variables}), do: variables

  defp variables_param(%{"variables" => json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = variables} -> variables
      _other -> nil
    end
  end

  defp variables_param(_params), do: nil

  # `{"KEY": "value", "staging/KEY": "value"}`, as JSON or JSON text; a
  # value that is not text is refused by name, never by value: these are
  # secrets, and neither they nor the refusal's input are logged.
  defp secrets_param(%{"secrets" => %{} = secrets}) do
    case Enum.find(secrets, fn {_name, value} -> not is_binary(value) end) do
      nil -> {:ok, secrets}
      {name, _value} -> {:error, "secrets: the value of #{name} must be text"}
    end
  end

  defp secrets_param(%{"secrets" => ""}), do: {:ok, %{}}

  defp secrets_param(%{"secrets" => json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = secrets} -> secrets_param(%{"secrets" => secrets})
      _other -> {:error, "secrets must be a JSON object of names to text values"}
    end
  end

  defp secrets_param(%{"secrets" => _other}),
    do: {:error, "secrets must be a JSON object of names to text values"}

  defp secrets_param(_params), do: {:ok, %{}}

  defp parse_mode(mode_str) do
    case Importer.mode_from_string(mode_str) do
      {:ok, mode} ->
        {:ok, mode}

      :error ->
        {:error,
         "Unknown import_mode #{inspect(mode_str)}: expected create_only, update_existing or overwrite_all"}
    end
  end

  @include_params Enum.map(Importer.groups(), &{"include_#{&1}", :"include_#{&1}"})
  @include_names Enum.map(@include_params, &elem(&1, 0))

  # Absent means yes: the endpoint applies what the file contains, which is
  # where the import page's Include row starts too. Anything but a boolean
  # (or its string form, for multipart) is a 400 rather than a guess, and so
  # is a group the server does not know: ignored, it would import the group
  # the caller asked to leave out.
  defp include_opts(params) do
    case Enum.filter(Map.keys(params), &unknown_include?/1) do
      [] ->
        known_include_opts(params)

      unknown ->
        {:error,
         "Unknown #{Enum.join(unknown, ", ")}: expected one of #{Enum.join(@include_names, ", ")}"}
    end
  end

  defp unknown_include?("include_" <> _group = param), do: param not in @include_names
  defp unknown_include?(_param), do: false

  defp known_include_opts(params) do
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

  @leave_out_params [
    {"leave_out_schemas", :leave_out_schemas},
    {"leave_out_api_definitions", :leave_out_api_definitions}
  ]

  # A list of names (JSON, or repeated `name[]` fields), that list as JSON
  # text, or one name as plain text. Absent or null leaves nothing out;
  # any other shape is a 400 rather than a guess, naming the shape only:
  # the value itself can be anything a client sent, of any size.
  defp leave_out_opts(params) do
    Enum.reduce_while(@leave_out_params, {:ok, []}, fn {param, key}, {:ok, acc} ->
      case names_param(Map.get(params, param)) do
        {:ok, names} ->
          {:cont, {:ok, [{key, names} | acc]}}

        {:error, shape} ->
          {:halt, {:error, "Invalid #{param}: expected a list of names, got #{shape}"}}
      end
    end)
  end

  defp names_param(nil), do: {:ok, []}

  defp names_param(names) when is_list(names) do
    if Enum.all?(names, &is_binary/1),
      do: {:ok, names},
      else: {:error, "a list holding something other than text"}
  end

  defp names_param("[" <> _rest = json) do
    case Jason.decode(json) do
      {:ok, names} when is_list(names) -> names_param(names)
      _other -> {:error, "text that is not a JSON list"}
    end
  end

  defp names_param(name) when is_binary(name), do: {:ok, [name]}
  defp names_param(map) when is_map(map), do: {:error, "an object"}
  defp names_param(_other), do: {:error, "a number or a boolean"}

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
