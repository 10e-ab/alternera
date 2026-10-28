defmodule AlterneraProxy.Assistant.NoVendorNameTest do
  @moduledoc """
  The assistant's surfaces never name the coding agent's vendor product
  (spec 057, D2 §6): the UI says "assistant" or "coding agent". The one
  module that knows the product, `Assistant.Agent.Claude`, is outside the
  web layer and is not scanned; the MCP setup page of the guide, which
  tells people how to register the proxy in that product, is not an
  assistant surface either.
  """

  use ExUnit.Case, async: true

  alias Ash.Resource.Info

  @root Path.expand("../../..", __DIR__)
  @vendor ~r/\bClaude\b/

  defp assistant_files do
    [
      "lib/alternera_proxy_web/**/*assistant*",
      "lib/alternera_proxy_web/**/*assistant*/**/*",
      "assets/js/**/*assistant*",
      "docs/user/assistant.md"
    ]
    |> Enum.flat_map(&Path.wildcard(Path.join(@root, &1)))
    |> Enum.filter(&File.regular?/1)
    |> Enum.uniq()
  end

  test "the assistant's own files do not name the vendor product" do
    files = assistant_files()
    assert Path.join(@root, "docs/user/assistant.md") in files

    offenders =
      for file <- files,
          {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(@vendor, line),
          do: "#{Path.relative_to(file, @root)}:#{number}"

    assert offenders == []
  end

  test "the user-facing descriptions of the assistant do not name it either" do
    descriptions =
      [
        {AlterneraProxy.Accounts.Tenant, :assistant_data_access},
        {AlterneraProxy.Accounts.InstallationSettings, :assistant_backends},
        {AlterneraProxy.Accounts.InstallationSettings, :assistant_enabled},
        {AlterneraProxy.Accounts.InstallationSettings, :assistant_retention_days}
      ]
      |> Enum.map(fn {resource, name} ->
        Info.attribute(resource, name).description
      end)

    for text <- [AlterneraProxy.Licensing.description(:assistant) | descriptions] do
      assert is_binary(text)
      refute Regex.match?(@vendor, text), text
    end
  end
end
