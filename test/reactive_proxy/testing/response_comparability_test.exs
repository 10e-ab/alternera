defmodule ReactiveProxy.Testing.ResponseComparabilityTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.{ResponseComparability, ResponseDiffer}

  defp response(attrs) do
    Map.merge(
      %{
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"name":"Alice"}),
        response_content_type: "application/json"
      },
      attrs
    )
  end

  describe "sourceable?/2" do
    test "an exchange in the test's own status class may be a source" do
      assert ResponseComparability.sourceable?(200, 200)
      assert ResponseComparability.sourceable?(200, 201)
      assert ResponseComparability.sourceable?(404, 403)
    end

    test "a different status class never may" do
      refute ResponseComparability.sourceable?(200, 500)
      refute ResponseComparability.sourceable?(200, 404)
      refute ResponseComparability.sourceable?(404, 200)
    end

    test "an unknown status on either side passes - there is nothing to judge" do
      assert ResponseComparability.sourceable?(nil, 500)
      assert ResponseComparability.sourceable?(200, nil)
    end
  end

  describe "statuses_comparable?/3" do
    test "equal statuses always compare" do
      assert ResponseComparability.statuses_comparable?(200, 200, %{})
    end

    test "a difference is an open question until the rules answer it" do
      refute ResponseComparability.statuses_comparable?(200, 201, %{})
    end

    test "allowed_status_codes declares the pair equivalent" do
      rules = %{"status_code" => %{"allowed_status_codes" => [200, 201]}}

      assert ResponseComparability.statuses_comparable?(200, 201, rules)
      refute ResponseComparability.statuses_comparable?(200, 202, rules)
    end

    test "an ignored transition declares one direction equivalent" do
      rules = %{
        "status_code" => %{"ignored_transitions" => [%{"from" => 200, "to" => 201}]}
      }

      assert ResponseComparability.statuses_comparable?(200, 201, rules)
    end

    test "a blanket ignore_changes covers everything" do
      rules = %{"status_code" => %{"ignore_changes" => true}}

      assert ResponseComparability.statuses_comparable?(200, 204, rules)
    end
  end

  describe "bodies_comparable?/2" do
    test "the same family compares, parameters and casing included" do
      assert ResponseComparability.bodies_comparable?(
               "application/json",
               "application/json; charset=utf-8"
             )

      assert ResponseComparability.bodies_comparable?("TEXT/HTML", "text/html")
    end

    test "different families do not" do
      refute ResponseComparability.bodies_comparable?("application/json", "text/html")
      refute ResponseComparability.bodies_comparable?("application/json", "image/png")
    end

    test "an unknown content type passes - a missing recording is not a change" do
      assert ResponseComparability.bodies_comparable?(nil, "text/html")
      assert ResponseComparability.bodies_comparable?("application/json", "")
    end
  end

  # The differ is where the rules above actually bite, and all three consumers
  # (checker, sweeper, review modal) go through it.
  describe "ResponseDiffer.generate_diff/3" do
    test "compares everything when the statuses match" do
      diff =
        ResponseDiffer.generate_diff(
          response(%{}),
          response(%{response_text_body: ~s({"name":"Bob"})})
        )

      assert diff.skipped_comparison == nil
      assert ResponseDiffer.has_changes?(diff)
      assert diff.response_diff =~ "Bob"
    end

    test "compares nothing below the status while the statuses differ" do
      diff =
        ResponseDiffer.generate_diff(
          response(%{}),
          response(%{
            status_code: 201,
            response_text_body: ~s({"name":"Bob"}),
            response_headers: %{"content-type" => "application/json", "x-api" => "2"}
          })
        )

      assert diff.skipped_comparison == :status_mismatch
      assert diff.status_code_changed
      assert diff.response_diff == nil
      assert diff.headers_diff == %{}
      # Still reviewable: the status itself is the finding.
      assert ResponseDiffer.has_changes?(diff)
    end

    test "resumes comparing once the rules allow both statuses" do
      rules = %{"status_code" => %{"allowed_status_codes" => [200, 201]}}

      diff =
        ResponseDiffer.generate_diff(
          response(%{}),
          response(%{status_code: 201, response_text_body: ~s({"name":"Bob"})}),
          rules
        )

      assert diff.skipped_comparison == nil
      assert diff.response_diff =~ "Bob"
    end

    test "skips only the body when the content type changed, keeping headers" do
      diff =
        ResponseDiffer.generate_diff(
          response(%{}),
          response(%{
            response_text_body: "<html>Blocked</html>",
            response_content_type: "text/html",
            response_headers: %{"content-type" => "text/html"}
          })
        )

      assert diff.skipped_comparison == :content_type_mismatch
      assert diff.response_diff == nil
      # The change is not hidden - content-type is a stable header.
      assert diff.headers_diff["content-type"]
      assert ResponseDiffer.has_changes?(diff)
    end

    test "skipped comparisons carry a stable summary so duplicates collapse" do
      exchange =
        response(%{response_text_body: "<html>a</html>", response_content_type: "text/html"})

      other =
        response(%{response_text_body: "<html>b</html>", response_content_type: "text/html"})

      assert ResponseDiffer.generate_diff(response(%{}), exchange).diff_summary ==
               ResponseDiffer.generate_diff(response(%{}), other).diff_summary
    end

    test "skip_reason/1 explains what was not compared" do
      assert ResponseDiffer.skip_reason(%{skipped_comparison: :status_mismatch}) =~ "status"

      assert ResponseDiffer.skip_reason(%{skipped_comparison: :content_type_mismatch}) =~
               "content"

      assert ResponseDiffer.skip_reason(%{skipped_comparison: nil}) == nil
    end
  end
end
