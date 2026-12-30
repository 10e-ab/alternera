defmodule Alternera.Pipelines.SecretValueCallSitesTest do
  @moduledoc """
  Holds `lib/` to resolving pipeline secrets at the wire (046: resolve at
  the wire, FR-010 "no value comparison anywhere").

  A step never sees a secret's value: it writes `{{secret.NAME.TOKEN}}`
  and `Pipelines.WireSecrets` swaps in the value where bytes leave the
  proxy. That holds only while nothing else reads the value. A second
  reader is how a value ends up in a recording, a log line or a match, so a
  new call to `TenantVars.secret_value/2` or to
  `VariableSubstitutor.load_variables_with_secrets/2` has to be listed
  below with the reason it is not a leak.

  `test.changed` does not select source-scan tests; run this file when
  touching secret handling.
  """
  use ExUnit.Case, async: true

  @readers %{
    "secret_value(" => %{
      "lib/alternera/pipelines/wire_secrets.ex" => "the wire writer itself",
      "lib/alternera/pipelines/tenant_vars.ex" => "the definition",
      "lib/alternera/plugins/plugin_host.ex" =>
        "Plugin.Secret.reveal/3 for a field declared reveal: true; the value comes back " <>
          "wrapped in %Plugin.Secret{}, which no log, output or encoder can carry; and " <>
          "Plugin.Secret.values/4, the values a reveal: true text sends out whole (a Camel " <>
          "step's written routes), whose caller scrubs them from what comes back"
    },
    "load_variables_with_secrets(" => %{
      "lib/alternera/pipelines/tenant_vars.ex" =>
        "loads the tenant's variables into the cache WireSecrets reads",
      "lib/alternera/pipelines/hooks.ex" => "the hook TenantVars calls; it only passes it on",
      "lib/alternera/application/pipelines_hooks.ex" =>
        "the hook's implementation; it only passes it on",
      "lib/alternera/testing/variable_substitutor.ex" =>
        "mocks and probes substitute variables into what the proxy sends; the definition",
      "lib/alternera/testing/probe_executor.ex" => "a probe's outbound request",
      "lib/alternera/testing/test_executor.ex" =>
        "a test's assertions compare with the variables they name; it asks which are secret " <>
          "so that a result reports the reference and never the value",
      "lib/alternera/testing/test_matcher.ex" =>
        "a mock's or spy's conditions compare with the variables they name; it asks which " <>
          "are secret so that the details kept with the execution hold none of their values"
    }
  }

  for {call, allowed} <- @readers do
    test "only the listed modules call #{call}" do
      offenders =
        for path <- Path.wildcard("lib/**/*.ex"),
            not Map.has_key?(unquote(Macro.escape(allowed)), path),
            {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            String.contains?(line, unquote(call)),
            not String.starts_with?(String.trim_leading(line), "#"),
            do: "#{path}:#{number}: #{String.trim(line)}"

      assert offenders == [],
             "a new reader of secret values; resolve at the wire through " <>
               "Pipelines.WireSecrets, or list the file with the reason:\n" <>
               Enum.join(offenders, "\n")
    end

    test "every module listed for #{call} still calls it" do
      for path <- Map.keys(unquote(Macro.escape(allowed))) do
        assert File.read!(path) =~ unquote(call), "#{path} no longer calls #{unquote(call)}"
      end
    end
  end
end
