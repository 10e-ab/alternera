defmodule Alternera.SdkTagTest do
  @moduledoc """
  The proxy, every package under `packages/` and `examples/my_script` take the
  SDK's packages through an `sdk/1` helper of their own in `mix.exs`, each
  naming the alternera-sdk release tag. A package is also tested on its own
  (`cd packages/<name> && mix test`), where its own tag is the one it gets:
  inside the proxy the root's overrides it, so a package left on an older
  tag would be tested in CI against an SDK the proxy no longer runs.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @sdk_apps ~w(alternera_plugin_sdk alternera_plugin_editor alternera_ui_kit
               alternera_resource_sdk alternera_resource_ui)

  defp mix_files do
    [Path.join(@root, "mix.exs"), Path.join(@root, "examples/my_script/mix.exs")] ++
      Path.wildcard(Path.join(@root, "packages/*/mix.exs"))
  end

  defp relative(path), do: Path.relative_to(path, @root)

  defp tags(source) do
    Regex.scan(~r|git: "https://github.com/10e-ab/alternera-sdk\.git",\s*tag: "([^"]+)"|, source,
      capture: :all_but_first
    )
    |> List.flatten()
  end

  defp names_sdk?(source),
    do: Enum.any?(@sdk_apps, &String.contains?(source, ":" <> &1))

  test "every mix.exs that takes the SDK names the root's tag" do
    [root_tag] = tags(File.read!(Path.join(@root, "mix.exs")))

    for path <- mix_files(), source = File.read!(path), names_sdk?(source) do
      assert tags(source) == [root_tag],
             "#{relative(path)} names the SDK at #{inspect(tags(source))}, the proxy at #{root_tag}"
    end
  end

  defp sdk_helper(source) do
    case Regex.run(~r/^  defp sdk\(app\) do\n.*?\n  end\n/ms, source) do
      [helper] -> helper
      nil -> nil
    end
  end

  # Each copy of the helper is the root's, so the copies cannot drift: a
  # change to how the SDK is fetched is made in all of them at once.
  test "every sdk/1 is the root's" do
    root_helper = sdk_helper(File.read!(Path.join(@root, "mix.exs")))
    assert root_helper, "mix.exs has no sdk/1"

    for path <- mix_files(), source = File.read!(path), names_sdk?(source) do
      assert sdk_helper(source) == root_helper,
             "#{relative(path)}'s sdk/1 differs from the one in mix.exs"
    end
  end

  test "an SDK package is named only through sdk/1" do
    for path <- mix_files(),
        source = File.read!(path),
        app <- @sdk_apps,
        String.contains?(source, "{:#{app},") do
      flunk("#{relative(path)} names #{app} directly; use sdk(:#{app})")
    end
  end
end
