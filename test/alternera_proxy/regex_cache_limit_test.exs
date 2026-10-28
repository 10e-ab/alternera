defmodule AlterneraProxy.RegexCacheLimitTest do
  @moduledoc """
  The match limit on a regex that is already compiled. `Regex.match?/2` and
  `Regex.replace/3` run under the VM's default limit, a hundred times the
  cache's, and report a match that ran past it as "no match": about 120 ms
  for one attempt of the pattern below, and a replacement that silently
  returns its input.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.RegexCache

  # Backtracks without end on a run of `a` that the anchor then refuses.
  @backtracking Regex.compile!("secret=(a+)+$")
  @subject "secret=" <> String.duplicate("a", 40) <> "!"

  setup do
    # The test environment logs nothing; these tests read the warning.
    # Shared with regex_condition_limit_test, which is async too.
    raise_module_level(RegexCache, :warning)
  end

  describe "match_compiled?/2" do
    test "matches like Regex.match?/2" do
      assert RegexCache.match_compiled?(~r/^api\/\d+$/, "api/12")
      refute RegexCache.match_compiled?(~r/^api\/\d+$/, "api/x")
      assert RegexCache.match_compiled?(~r/HELLO/i, "say hello")
    end

    test "a match that runs past the limit is no match, and is reported" do
      log = capture_log(fn -> refute RegexCache.match_compiled?(@backtracking, @subject) end)

      assert log =~ "match_limit"
      assert log =~ "secret=(a+)+$"
    end
  end

  describe "run_compiled/2" do
    test "tells a match that ran past the limit from no match" do
      assert {:ok, true} = RegexCache.run_compiled(~r/b/, "abc")
      assert {:ok, false} = RegexCache.run_compiled(~r/x/, "abc")
      assert {:error, :match_limit} = RegexCache.run_compiled(@backtracking, @subject)
    end
  end

  describe "replace/3" do
    test "replaces every match with what the function returns for it" do
      assert {:ok, "a=<1> b=<22>"} =
               RegexCache.replace(~r/\d+/, "a=1 b=22", fn match -> "<#{match}>" end)
    end

    test "removes every match for an empty replacement" do
      assert {:ok, "a= b="} = RegexCache.replace(~r/\d+/, "a=1 b=22", "")
    end

    test "a replacement string may refer to a group" do
      assert {:ok, "/v2/users"} = RegexCache.replace(~r/^\/v1\/(.*)$/, "/v1/users", "/v2/\\1")
    end

    test "no match returns the subject" do
      assert {:ok, "abc"} = RegexCache.replace(~r/x/, "abc", "y")
      assert {:ok, "abc"} = RegexCache.replace(~r/x/, "abc", fn _ -> "y" end)
    end

    test "keeps bytes that are not UTF-8 around a match" do
      subject = <<0xFF, "k=1", 0xFE>>
      assert {:ok, <<0xFF, "k=X", 0xFE>>} = RegexCache.replace(~r/1/, subject, fn _ -> "X" end)
    end

    test "a match that runs past the limit is an error, not the subject unchanged" do
      assert {:error, :match_limit} = RegexCache.replace(@backtracking, @subject, "")
      assert {:error, :match_limit} = RegexCache.replace(@backtracking, @subject, fn _ -> "" end)
      assert {:error, :match_limit} = RegexCache.replace(@backtracking, @subject, "\\1")
    end
  end
end
