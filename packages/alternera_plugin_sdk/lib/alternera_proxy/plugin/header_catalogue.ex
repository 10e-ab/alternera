defmodule AlterneraProxy.Plugin.HeaderCatalogue do
  @moduledoc """
  The HTTP headers an editor suggests when nothing was recorded: the common
  request and response header names, each with a line saying what it is,
  and the values typically written into each.

  It is data, with no LiveView in it, so a step editor, a condition editor
  or the assistant can all read it. `AlterneraProxy.Plugin.Editor.HeaderSuggestions`
  turns it into what a `<.suggest_input>` reads, with the source exchange's
  recorded names put first.

  Names are spelled the way documentation spells them (`Content-Type`);
  HTTP compares them ignoring case, and so do `values/2` and the editors'
  merge with recorded names. The framing headers a proxy or its transport
  writes (`Content-Length`, `Transfer-Encoding`, `Connection`, `TE`,
  `Upgrade`, `Keep-Alive`) are left out: a step that sets them changes
  nothing or breaks the message.

  A value may be only the start of one: `Bearer ` ends in a space, so a
  pick leaves the cursor where the token goes.
  """

  @typedoc "A value typically written into a header, with what it means."
  @type value :: %{value: String.t(), description: String.t() | nil}

  @typedoc "A header: its name, what it is, and its typical values (possibly none)."
  @type header :: %{name: String.t(), description: String.t(), values: [value()]}

  @typedoc "Which message a header is written into."
  @type side :: :request | :response

  @content_types [
    {"application/json", "JSON"},
    {"application/json; charset=utf-8", "JSON, with its character set"},
    {"application/x-www-form-urlencoded", "An HTML form's fields, URL-encoded"},
    {"multipart/form-data", "Form fields and files in parts"},
    {"text/plain", "Plain text"},
    {"text/plain; charset=utf-8", "Plain text, with its character set"},
    {"text/html", "HTML"},
    {"text/html; charset=utf-8", "HTML, with its character set"},
    {"text/csv", "Comma-separated values"},
    {"application/xml", "XML"},
    {"text/xml", "XML, as text"},
    {"application/octet-stream", "Bytes of no particular type"},
    {"application/pdf", "PDF"},
    {"application/graphql", "A GraphQL query"},
    {"application/problem+json", "An error described as JSON (RFC 9457)"},
    {"text/event-stream", "Server-sent events"},
    {"application/ndjson", "One JSON value per line"}
  ]

  @codings [
    {"gzip", "gzip compression"},
    {"br", "Brotli compression"},
    {"deflate", "zlib compression"},
    {"zstd", "Zstandard compression"},
    {"identity", "Not compressed"}
  ]

  @languages [
    {"en", "English"},
    {"en-US", "English, as in the United States"},
    {"en-GB", "English, as in the United Kingdom"},
    {"en-US,en;q=0.9", "English, preferring the United States"},
    {"*", "Any language"}
  ]

  @request [
    {"Accept", "Media types the client takes in the response",
     [
       {"application/json", "JSON"},
       {"*/*", "Anything"},
       {"text/html", "HTML"},
       {"text/plain", "Plain text"},
       {"application/xml", "XML"},
       {"text/event-stream", "Server-sent events"},
       {"application/json, text/plain, */*", "JSON first, then text, then anything"},
       {"text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "What a browser asks for a page"}
     ]},
    {"Accept-Encoding", "Compressions the client can decode",
     @codings ++ [{"gzip, deflate, br", "Any of the three common ones"}]},
    {"Accept-Language", "Languages the client prefers", @languages},
    {"Authorization", "Credentials for the server",
     [
       {"Bearer ", "A token, such as an OAuth 2.0 access token"},
       {"Basic ", "user:password, Base64-encoded"},
       {"Digest ", "A digest challenge's answer"},
       {"ApiKey ", "An API key (a common, unstandardised scheme)"}
     ]},
    {"Cache-Control", "How caches may answer this request",
     [
       {"no-cache", "Revalidate with the origin before a cached answer"},
       {"no-store", "Store neither request nor response"},
       {"max-age=0", "Take no cached answer older than this"},
       {"max-stale", "Take a cached answer past its age"},
       {"only-if-cached", "Answer from a cache or not at all"},
       {"no-transform", "Do not change the body"}
     ]},
    {"Content-Encoding", "The compression the body is sent in", @codings},
    {"Content-Language", "The language of the body", @languages -- [{"*", "Any language"}]},
    {"Content-Type", "Media type of the body", @content_types},
    {"Cookie", "Cookies the client stores for the site", []},
    {"Forwarded", "The client and protocol, as proxies saw them (RFC 7239)",
     [{"for=192.0.2.60;proto=https;by=203.0.113.43", "Example: client, protocol and proxy"}]},
    {"Host", "The host and port the request is for", []},
    {"Idempotency-Key", "A key that makes a retried request safe to repeat", []},
    {"If-Match", "Act only if the resource's ETag is one of these",
     [{"*", "Act only if the resource exists"}]},
    {"If-Modified-Since", "Answer only if changed since this date", []},
    {"If-None-Match", "Answer only if the ETag is none of these",
     [{"*", "Act only if the resource does not exist"}]},
    {"If-Unmodified-Since", "Act only if unchanged since this date", []},
    {"Origin", "The site the request comes from", []},
    {"Pragma", "The HTTP/1.0 form of Cache-Control",
     [{"no-cache", "Do not answer from a cache"}]},
    {"Prefer", "Optional behaviour the client asks for (RFC 7240)",
     [
       {"return=minimal", "Answer with no body"},
       {"return=representation", "Answer with the resource"},
       {"respond-async", "Accept the request now, finish it later"},
       {"wait=10", "Wait this many seconds before answering async"}
     ]},
    {"Range", "Part of the resource to send",
     [
       {"bytes=0-1023", "The first kilobyte"},
       {"bytes=0-", "From the start to the end"},
       {"bytes=-500", "The last 500 bytes"}
     ]},
    {"Referer", "The page the request was made from", []},
    {"traceparent", "W3C Trace Context: the trace and parent span", []},
    {"tracestate", "W3C Trace Context: vendor trace data", []},
    {"User-Agent", "The client software", []},
    {"X-API-Key", "An API key (common, unstandardised)", []},
    {"X-Correlation-ID", "An id that ties related requests together", []},
    {"X-Forwarded-For", "The client's address, and the proxies' on the way", []},
    {"X-Forwarded-Host", "The host the client asked for", []},
    {"X-Forwarded-Proto", "The protocol the client used",
     [{"https", "The client used HTTPS"}, {"http", "The client used plain HTTP"}]},
    {"X-Request-ID", "An id for this request, carried into logs", []},
    {"X-Requested-With", "Marks a script's request", [{"XMLHttpRequest", "Sent by a script"}]}
  ]

  @response [
    {"Access-Control-Allow-Credentials", "CORS: the browser may send credentials",
     [{"true", "Credentials allowed"}]},
    {"Access-Control-Allow-Headers", "CORS: request headers the site may send",
     [{"Content-Type, Authorization", "The two most asked for"}, {"*", "Any header"}]},
    {"Access-Control-Allow-Methods", "CORS: methods the site may use",
     [{"GET, POST, PUT, PATCH, DELETE, OPTIONS", "The common methods"}, {"*", "Any method"}]},
    {"Access-Control-Allow-Origin", "CORS: sites that may read the response",
     [{"*", "Any site"}, {"null", "No site (an opaque origin)"}]},
    {"Access-Control-Expose-Headers", "CORS: response headers a script may read", []},
    {"Access-Control-Max-Age", "CORS: seconds a preflight answer is kept",
     [{"600", "Ten minutes"}, {"86400", "A day"}]},
    {"Age", "Seconds the response has been in a cache", []},
    {"Allow", "Methods the resource supports", [{"GET, HEAD, OPTIONS", "Read only"}]},
    {"Cache-Control", "How caches may keep the response",
     [
       {"no-store", "Do not store it"},
       {"no-cache", "Store it, but revalidate before use"},
       {"private", "Only the client may store it"},
       {"public", "Any cache may store it"},
       {"max-age=3600", "Fresh for an hour"},
       {"public, max-age=31536000, immutable", "A versioned file: keep for a year"},
       {"must-revalidate", "Revalidate once stale"},
       {"s-maxage=600", "Fresh for ten minutes in shared caches"}
     ]},
    {"Content-Disposition", "Show the body, or save it as a file",
     [
       {"inline", "Show it"},
       {"attachment", "Save it"},
       {~s(attachment; filename="file.txt"), "Save it under this name"}
     ]},
    {"Content-Encoding", "The compression the body is sent in", @codings},
    {"Content-Language", "The language of the body", @languages -- [{"*", "Any language"}]},
    {"Content-Security-Policy", "Where the page may load content from",
     [{"default-src 'self'", "Only from its own origin"}]},
    {"Content-Type", "Media type of the body", @content_types},
    {"ETag", "A version tag of the resource", []},
    {"Expires", "When the response goes stale (Cache-Control wins)", [{"0", "Already stale"}]},
    {"Last-Modified", "When the resource last changed", []},
    {"Location", "Where a redirect or a created resource is", []},
    {"Referrer-Policy", "What the browser sends as Referer",
     [
       {"no-referrer", "Nothing"},
       {"same-origin", "Only within the site"},
       {"strict-origin-when-cross-origin", "The origin only, when leaving the site"}
     ]},
    {"Retry-After", "When to try again: seconds or a date", [{"120", "In two minutes"}]},
    {"Server", "The server software", []},
    {"Set-Cookie", "A cookie for the client to store",
     [{"name=value; Path=/; HttpOnly; Secure; SameSite=Lax", "A common, careful cookie"}]},
    {"Strict-Transport-Security", "Use HTTPS for this host from now on",
     [
       {"max-age=31536000", "For a year"},
       {"max-age=31536000; includeSubDomains", "For a year, subdomains too"}
     ]},
    {"Vary", "Request headers the response depends on",
     [
       {"Accept-Encoding", "The compression"},
       {"Origin", "The calling site"},
       {"Accept", "The media type"}
     ]},
    {"WWW-Authenticate", "How to authenticate, with a 401",
     [{"Bearer", "A token"}, {~s(Basic realm="api"), "User and password"}]},
    {"X-Content-Type-Options", "Do not guess the media type",
     [{"nosniff", "Trust Content-Type"}]},
    {"X-Frame-Options", "Who may show the page in a frame",
     [{"DENY", "No one"}, {"SAMEORIGIN", "Only the site itself"}]},
    {"X-Request-ID", "An id for this request, carried into logs", []}
  ]

  build = fn entries ->
    entries
    |> Enum.map(fn {name, description, values} ->
      %{
        name: name,
        description: description,
        values: Enum.map(values, fn {value, meaning} -> %{value: value, description: meaning} end)
      }
    end)
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  @request_headers build.(@request)
  @response_headers build.(@response)

  # Each side's values by the lower-case name, built once at compile time.
  by_name = fn headers -> Map.new(headers, &{String.downcase(&1.name), &1.values}) end
  @request_values by_name.(@request_headers)
  @response_values by_name.(@response_headers)

  @doc """
  The headers of `side`, sorted by name ignoring case.

  ## Examples

      iex> AlterneraProxy.Plugin.HeaderCatalogue.headers(:request) |> Enum.map(& &1.name) |> Enum.take(2)
      ["Accept", "Accept-Encoding"]
  """
  @spec headers(side()) :: [header()]
  def headers(:request), do: @request_headers
  def headers(:response), do: @response_headers

  @doc "The header names of `side`, in `headers/1`'s order."
  @spec names(side()) :: [String.t()]
  def names(side), do: Enum.map(headers(side), & &1.name)

  @doc """
  The typical values of the header `name` in `side`, matched ignoring case
  and surrounding blanks; `[]` for a header without any or not in the
  catalogue.

  ## Examples

      iex> AlterneraProxy.Plugin.HeaderCatalogue.values(:request, " content-type ") |> hd()
      %{value: "application/json", description: "JSON"}
  """
  @spec values(side(), String.t() | nil) :: [value()]
  def values(_side, nil), do: []

  def values(side, name) when is_binary(name) do
    key = name |> String.trim() |> String.downcase()
    Map.get(values_by_name(side), key, [])
  end

  defp values_by_name(:request), do: @request_values
  defp values_by_name(:response), do: @response_values
end
