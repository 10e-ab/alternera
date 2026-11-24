defmodule AlterneraProxy.Resource.Domain do
  @moduledoc """
  The Ash domain of a resource package: one per package, and its id names the
  package everywhere (the Postgres schema `resources_<id>`, the resource names
  `"<id>.<resource id>"`, the REST paths).

      defmodule Finance.Resources do
        use AlterneraProxy.Resource.Domain, id: "finance"

        resources do
          resource Finance.Currency
        end
      end

  Options:

  - `:id` (required): `^[a-z][a-z0-9_]{0,30}$`, unique in a build.
  - `:sdk`: the contract major the package is written against, the current
    one (`AlterneraProxy.Resource.sdk_version/0`) by default. The proxy
    refuses a package written against another.
  - `:docs`: the package's page of the user guide, a Markdown file relative
    to the domain's source file. It is read at compile time and embedded,
    so the package carries it with no file at run time
    (`__resource_package__/0`'s `docs`, nil without one). Its front matter
    needs `title`, `section: Resource packages`, `order`, `summary` and
    `verified`; the proxy appends a reference generated from the
    resources, and gates the page with the resources licence.
  - `:authorize`: whether a call on the package's resources may skip their
    policies. `:always` (the default): every call is authorised, and a call
    that passes `authorize?: false` is refused with
    `Ash.Error.Forbidden.DomainRequiresAuthorization`, so the policies
    decide whoever calls, the package's own UI included. `:by_default`:
    Ash's default, a call is authorised unless it says `authorize?: false`,
    for a package whose own code does work on the system's behalf. Work
    for the system under `:always` passes the system actor,
    `%{system: true}`, which the policy prefix lets through.

  `use` expands to `use Ash.Domain` with `AshJsonApi.Domain` and
  `AshPaperTrail.Domain` and defines `__resource_package__/0`. The version
  resources are listed by `AlterneraProxy.Resource.DomainExtension`, not by
  AshPaperTrail's `include_versions?` (see that module for why). A package's domain is never in the proxy's
  `ash_domains`, so it does not ask to be.
  """

  defmacro __using__(opts) do
    id = Keyword.fetch!(opts, :id)
    sdk = Keyword.get(opts, :sdk, AlterneraProxy.Resource.sdk_version())
    docs = Keyword.get(opts, :docs)
    authorize = Keyword.get(opts, :authorize, :always)

    unless AlterneraProxy.Resource.valid_id?(id) do
      raise ArgumentError,
            "#{inspect(__CALLER__.module)}: package id #{inspect(id)} must match ^[a-z][a-z0-9_]{0,30}$"
    end

    unless is_integer(sdk) and sdk > 0 do
      raise ArgumentError, "#{inspect(__CALLER__.module)}: sdk must be a positive integer"
    end

    unless authorize in [:always, :by_default] do
      raise ArgumentError,
            "#{inspect(__CALLER__.module)}: authorize must be :always or :by_default, got " <>
              inspect(authorize)
    end

    {docs, docs_path} = read_docs(docs, __CALLER__)

    {extensions, rest} =
      Keyword.pop(Keyword.drop(opts, [:id, :sdk, :docs, :authorize]), :extensions, [])

    ash_opts =
      Keyword.merge([validate_config_inclusion?: false], rest)
      |> Keyword.put(
        :extensions,
        Enum.uniq(
          [AlterneraProxy.Resource.DomainExtension, AshJsonApi.Domain, AshPaperTrail.Domain] ++
            extensions
        )
      )

    package = %{id: id, sdk: sdk, docs: docs, authorize: authorize}

    # A change to the page recompiles the domain.
    external = if docs_path, do: quote(do: @external_resource(unquote(docs_path)))

    quote do
      unquote(external)

      use Ash.Domain, unquote(ash_opts)

      authorization do
        authorize unquote(authorize)
      end

      @doc false
      def __resource_package__, do: unquote(Macro.escape(package))
    end
  end

  defp read_docs(nil, _caller), do: {nil, nil}

  defp read_docs(relative, caller) when is_binary(relative) do
    path = Path.expand(relative, Path.dirname(caller.file))

    case File.read(path) do
      {:ok, text} ->
        {text, path}

      {:error, reason} ->
        raise ArgumentError,
              "#{inspect(caller.module)}: docs: #{relative} could not be read (#{path}: #{:file.format_error(reason)})"
    end
  end

  defp read_docs(other, caller),
    do:
      raise(
        ArgumentError,
        "#{inspect(caller.module)}: docs: must be a path to a Markdown file, got #{inspect(other)}"
      )
end
