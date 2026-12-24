defmodule Alternera.Credo.Check.ProxyLowerCasing do
  use Credo.Check,
    id: "ALT0001",
    base_priority: :high,
    category: :warning,
    param_defaults: [
      files: [
        ~r{^lib/alternera/proxy/},
        ~r{^lib/alternera/(body_storage|data_redactor|assistant_traffic|http_utils)\.ex$},
        ~r{^lib/alternera/pipelines/runner\.ex$}
      ],
      excluded: [
        # Its boundary may not reference `Alternera.HeaderUtils`.
        ~r{^lib/alternera/proxy/streaming/h1_grammar\.ex$},
        # No head is handled here: search filters, host names of a site or
        # a token, a sign-in method's label.
        ~r{^lib/alternera/proxy/(http_exchange|passthrough_stats_collector)\.ex$},
        ~r{^lib/alternera/proxy/(reverse_sign_in|access_token|jwt_sign_in)\.ex$},
        ~r{^lib/alternera/proxy/reverse_site/validations/},
        ~r{^lib/alternera/proxy/site_cache/matcher\.ex$}
      ]
    ],
    explanations: [
      check: """
      The proxy's request path lower-cases nothing without saying what.

      A head's names are lower-cased once, where the head enters: the
      HTTP/1.1 parse (`Http1Head.parse_header_lines/1`) makes the
      lower-cased list, and an HTTP/2 list that passed
      `HeaderTranslator.validate_request/1` is lower case already, since the
      door refuses any other. Code after that matches the list's names as
      they are (`{"host", v}`, `List.keyfind/3`), and compares a name
      spelled as a client or a step wrote it with
      `Alternera.HeaderUtils.lower?/2`, `lower_in?/2` or `lower_among/2`,
      which lower-case nothing.

      So `String.downcase`, `Alternera.HeaderUtils.downcase/1` and
      `downcase_ascii/1` are not called here. What has to be lower-cased
      says which of two things it is:

        * `HeaderUtils.entering_name/1`: a header name where it enters in a
          spelling nobody has settled (a raw head line, a head a step, a
          mock or an answer wrote, an upstream's HTTP/2 head). A reviewer
          who sees it on a parsed or validated list has found the bug this
          check exists for.
        * `HeaderUtils.lower_value/1`: a value (a host, a scheme, a media
          type, `keep-alive`).

      Whether a name is lower case is `HeaderUtils.lower_case?/1`.
      """,
      params: [
        files: "The sources the rule holds for, as regular expressions on the path.",
        excluded: "Sources among them that are left out."
      ]
    ]

  @moduledoc false

  @impl Credo.Check
  def run(%SourceFile{} = source_file, params) do
    path = Path.relative_to_cwd(source_file.filename)
    files = Params.get(params, :files, __MODULE__)
    excluded = Params.get(params, :excluded, __MODULE__)

    if Enum.any?(files, &Regex.match?(&1, path)) and
         not Enum.any?(excluded, &Regex.match?(&1, path)) do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    else
      []
    end
  end

  defp traverse(
         {{:., _dot, [{:__aliases__, _alias, module}, function]}, meta, _args} = ast,
         issues,
         issue_meta
       )
       when module in [[:String], [:HeaderUtils], [:Alternera, :HeaderUtils]] and
              function in [:downcase, :downcase_ascii] do
    called = Enum.join(module, ".") <> "." <> Atom.to_string(function)

    issue =
      format_issue(issue_meta,
        message:
          "#{called} on the proxy's request path: match a parsed or decoded list's names " <>
            "as they are, or compare a spelled name with HeaderUtils.lower?/2. A name " <>
            "where it enters is HeaderUtils.entering_name/1, a value HeaderUtils.lower_value/1.",
        trigger: called,
        line_no: meta[:line]
      )

    {ast, [issue | issues]}
  end

  defp traverse(ast, issues, _issue_meta), do: {ast, issues}
end
