defmodule Magpie.Error do
  @moduledoc """
  Normalized Dropbox API error.

  Every Magpie function returns `{:error, %Magpie.Error{}}` when Dropbox
  answers with a non-success status:

    * `status` — the HTTP status code (e.g. `409`)
    * `summary` — Dropbox's `error_summary` string when present
      (e.g. `"path/not_found/.."`), `nil` otherwise
    * `body` — the full decoded error payload
    * `request_id` — Dropbox's request identifier, useful when contacting support
    * `endpoint` — normalized API route when the error came through the HTTP layer
    * `attempts` — number of HTTP attempts, including authentication replay
    * `retry_after` — server-requested delay in milliseconds, or `nil`

  It is also an exception, so it can be raised — `Magpie.Pager` streams do
  exactly that, since a `Stream` cannot return an error tuple
  mid-enumeration:

      case Magpie.Files.create_folder(client, "/Existing") do
        {:ok, %Magpie.FolderMetadata{} = folder} -> folder
        {:error, %Magpie.Error{status: 409, summary: "path/conflict" <> _}} -> :already_exists
        {:error, error} -> raise error
      end

  """

  defexception [:status, :body, :summary, :request_id, :endpoint, :retry_after, attempts: 1]

  @type t :: %__MODULE__{
          status: pos_integer(),
          body: term(),
          summary: String.t() | nil,
          request_id: String.t() | nil,
          endpoint: String.t() | nil,
          retry_after: non_neg_integer() | nil,
          attempts: non_neg_integer()
        }

  @doc """
  Builds a `Magpie.Error` from an HTTP status and a decoded response body,
  extracting Dropbox's `error_summary` when present.

  OAuth 2 errors (`Magpie.Auth`) have no `error_summary` — their `error`
  field is a plain string such as `"invalid_grant"`, which is used as the
  summary instead.

      iex> Magpie.Error.new(409, %{"error_summary" => "path/conflict/folder/.."}).summary
      "path/conflict/folder/.."

      iex> Magpie.Error.new(400, %{"error" => "invalid_grant"}).summary
      "invalid_grant"

  """
  def new(status, body, headers \\ [])

  def new(status, %{"error_summary" => summary} = body, headers),
    do: %__MODULE__{
      status: status,
      body: body,
      summary: summary,
      request_id: request_id(headers),
      retry_after: retry_after(headers)
    }

  def new(status, %{"error" => summary} = body, headers) when is_binary(summary),
    do: %__MODULE__{
      status: status,
      body: body,
      summary: summary,
      request_id: request_id(headers),
      retry_after: retry_after(headers)
    }

  def new(status, body, headers),
    do: %__MODULE__{
      status: status,
      body: body,
      summary: nil,
      request_id: request_id(headers),
      retry_after: retry_after(headers)
    }

  @doc """
  Returns a safe diagnostic map without response bodies or credentials.

  `:retry_after` is milliseconds, `:attempts` counts HTTP attempts (including
  an authentication replay), and `:endpoint` identifies the API route.
  """
  @spec diagnostics(t()) :: map()
  def diagnostics(%__MODULE__{} = error) do
    error
    |> Map.from_struct()
    |> Map.take([:status, :request_id, :endpoint, :retry_after, :attempts])
  end

  @doc "Returns the required scope reported by Dropbox, or nil."
  @spec required_scope(t()) :: String.t() | nil
  def required_scope(%__MODULE__{
        body: %{"error" => %{".tag" => "missing_scope", "required_scope" => scope}}
      })
      when is_binary(scope),
      do: scope

  def required_scope(_), do: nil

  @doc false
  def retry_after(headers) do
    case header(headers, "retry-after") do
      nil ->
        nil

      value when is_binary(value) ->
        case Integer.parse(value) do
          {seconds, ""} when seconds >= 0 -> seconds * 1000
          _ -> retry_date(value)
        end

      _ ->
        nil
    end
  end

  defp retry_date(value) do
    Req.Response.new(headers: [{"retry-after", value}])
    |> Req.Response.get_retry_after()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @doc "Returns whether an error represents a content integrity mismatch."
  @spec integrity?(term()) :: boolean()
  def integrity?(%Magpie.IntegrityError{}), do: true
  def integrity?(_), do: false

  @doc "Returns whether Dropbox reported that the requested resource was not found."
  @spec not_found?(term()) :: boolean()
  def not_found?(%__MODULE__{status: 409} = error), do: tagged?(error, "not_found")
  def not_found?(_), do: false

  @doc "Returns whether Dropbox reported a path, file, or folder conflict."
  @spec conflict?(term()) :: boolean()
  def conflict?(%__MODULE__{status: 409} = error), do: tagged?(error, "conflict")
  def conflict?(_), do: false

  @insufficient_space_tags ~w(
    insufficient_space
    team_folder_insufficient_space
    member_folder_insufficient_space
    team_folder_insufficient_quota
    member_folder_insufficient_quota
    insufficient_quota
  )

  @doc """
  Returns whether Dropbox refused a write, copy, or move for lack of storage:
  the user's quota, a team folder's limit, or a member folder's limit.
  """
  @spec insufficient_space?(term()) :: boolean()
  def insufficient_space?(%__MODULE__{status: 409} = error),
    do: Enum.any?(@insufficient_space_tags, &tagged?(error, &1))

  def insufficient_space?(_), do: false

  @doc """
  Returns whether the user has used up their monthly upload traffic, so
  uploads will keep failing until the allowance resets.
  """
  @spec upload_traffic_limit?(term()) :: boolean()
  def upload_traffic_limit?(%__MODULE__{status: 409} = error),
    do: tagged?(error, "upload_traffic_limit_reached")

  def upload_traffic_limit?(_), do: false

  @doc """
  Returns whether Dropbox refused a write because too many writes were already
  running in the same account or shared folder (`too_many_write_operations`).

  The write did not happen, so repeating it is safe. Magpie's upload flows
  already do so; `Magpie.Storage.put_many/3` with `commit: :batch` avoids most
  of the contention in the first place.
  """
  @spec too_many_write_operations?(term()) :: boolean()
  def too_many_write_operations?(%__MODULE__{} = error),
    do: tagged?(error, "too_many_write_operations")

  def too_many_write_operations?(_), do: false

  @doc """
  Returns the offset Dropbox expects next for an upload session when the error
  is an `incorrect_offset` rejection from `upload_session/append_v2` or
  `upload_session/finish`, and `nil` for any other error.

  Dropbox answers this way when an earlier request was processed but its
  response never arrived.

      iex> body = %{"error" => %{".tag" => "incorrect_offset", "correct_offset" => 8}}
      iex> Magpie.Error.correct_offset(Magpie.Error.new(409, body))
      8

  """
  @spec correct_offset(term()) :: non_neg_integer() | nil
  def correct_offset(error) do
    case upload_session_error(error) do
      {:incorrect_offset, offset} -> offset
      _ -> nil
    end
  end

  @doc false
  # What an error says about the upload session itself, whether it came from
  # append (the lookup error is the error) or from finish (it is wrapped in
  # `lookup_failed`).
  def upload_session_error(%__MODULE__{status: 409, body: %{"error" => error}}),
    do: session_lookup(error)

  def upload_session_error(_), do: nil

  defp session_lookup(%{".tag" => "lookup_failed", "lookup_failed" => lookup}),
    do: session_lookup(lookup)

  defp session_lookup(%{".tag" => "incorrect_offset", "correct_offset" => offset})
       when is_integer(offset) and offset >= 0,
       do: {:incorrect_offset, offset}

  defp session_lookup(%{".tag" => "not_found"}), do: :not_found
  defp session_lookup(%{".tag" => "closed"}), do: :closed
  defp session_lookup(_), do: nil

  @doc false
  # Builds the error of one entry of a batch result, whose failure arrives as
  # a tagged union inside a successful response instead of as an HTTP error.
  def from_failure(failure, endpoint) do
    summary = (failure |> tag_path() |> Enum.join("/")) <> "/.."

    %__MODULE__{
      status: 409,
      body: %{"error" => failure, "error_summary" => summary},
      summary: summary,
      endpoint: endpoint
    }
  end

  defp tag_path(%{".tag" => tag} = union) do
    case Map.get(union, tag) do
      %{".tag" => _} = nested -> [tag | tag_path(nested)]
      _ -> [tag]
    end
  end

  defp tag_path(_), do: ["other"]

  @doc "Returns whether Dropbox rate-limited the request."
  @spec rate_limited?(term()) :: boolean()
  def rate_limited?(%__MODULE__{status: 429}), do: true
  def rate_limited?(_), do: false

  @doc "Returns whether an error represents failed authentication or authorization."
  @spec auth?(term()) :: boolean()
  def auth?(%__MODULE__{status: status}) when status in [401, 403], do: true

  def auth?(%__MODULE__{} = error),
    do:
      Enum.any?(
        ["invalid_access_token", "expired_access_token", "invalid_grant"],
        &tagged?(error, &1)
      )

  def auth?(_), do: false

  @doc "Returns whether retrying the operation may succeed without changing it."
  @spec retryable?(term()) :: boolean()
  def retryable?(%__MODULE__{status: status}) when status == 429 or status in 500..599, do: true
  def retryable?(_), do: false

  defp tagged?(%__MODULE__{body: body, summary: summary}, tag) do
    contains_tag?(body, tag) or summary_has_segment?(summary, tag)
  end

  defp contains_tag?(%{".tag" => tag}, tag), do: true
  defp contains_tag?(%{tag: tag}, tag), do: true

  defp contains_tag?(map, tag) when is_map(map),
    do: Enum.any?(map, fn {_key, value} -> contains_tag?(value, tag) end)

  defp contains_tag?(list, tag) when is_list(list),
    do: Enum.any?(list, &contains_tag?(&1, tag))

  defp contains_tag?(_value, _tag), do: false

  defp summary_has_segment?(summary, tag) when is_binary(summary),
    do: tag in String.split(summary, "/", trim: true)

  defp summary_has_segment?(_summary, _tag), do: false

  defp request_id(headers), do: header(headers, "x-dropbox-request-id")

  defp header(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == name, do: value |> List.wrap() |> List.first()

      _ ->
        nil
    end)
  end

  defp header(_, _), do: nil

  @impl true
  def message(%__MODULE__{status: status, summary: nil, body: body}),
    do: "Dropbox returned status #{status}: #{inspect(body)}"

  def message(%__MODULE__{status: status, summary: summary}),
    do: "Dropbox returned status #{status}: #{summary}"
end
