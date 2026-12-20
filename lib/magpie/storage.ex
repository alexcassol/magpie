defmodule Magpie.Storage do
  @moduledoc """
  A small object-storage-style API backed by Dropbox.

  `Storage` is the convenient entry point for common application operations;
  `Magpie.Files` remains available when Dropbox-specific controls are needed.

      alias Magpie.Storage

      {:ok, %Magpie.FileMetadata{}} =
        Storage.put(client, "/reports/today.json", {:binary, ~s({"ok":true})})

      {:ok, contents} = Storage.get(client, "/reports/today.json")
      {:ok, "/tmp/today.json"} =
        Storage.download(client, "/reports/today.json", "/tmp/today.json")

  For bounded listings and application-owned checkpoints use `list_page/3` and
  `continue_list/3`. These return `Magpie.ListPage`; cursor resets explicitly
  require reconstruction through `Magpie.CursorError`. The consumer decides when
  to save a checkpoint. Existing `list/3` and `stream/3` remain unchanged.

  Upload sources are explicit:

    * `{:file, path}` streams a local file and automatically selects a single
      request or an upload session from its size;
    * `{:binary, iodata}` uploads in-memory content and makes the same choice;
    * `{:stream, enumerable}` always uses an upload session, buffering no more
      than one configured chunk between requests.

  Large `{:file, path}` uploads can continue after a restart from a saved
  `Magpie.UploadCheckpoint`, and `put_many/3` can commit a whole batch in one
  request with `commit: :batch`.

  Paths are Dropbox paths, not S3 bucket/key pairs. Temporary download URLs
  expire according to Dropbox's rules (normally after four hours).

  All operations accept `request: [...]` to override client HTTP options,
  retries and execution budget. Unknown/duplicate options and invalid values
  raise `ArgumentError` before I/O. Operational errors remain error tuples;
  bang functions and lazy streams raise. See the
  [configuration guide](configuration.html) for contracts and precedence.
  """

  alias Magpie.Error
  alias Magpie.Files
  alias Magpie.Files.ListFolder
  alias Magpie.Files.UploadSession
  alias Magpie.Metadata
  alias Magpie.Retry

  @type source :: {:file, Path.t()} | {:binary, iodata()} | {:stream, Enumerable.t()}
  @type result(value) :: {:ok, value} | {:error, Exception.t() | File.posix()}

  @batch_options Magpie.Options.batch_keys()
  @finish_batch "/files/upload_session/finish_batch_v2"
  @finish_batch_limit 1000

  @doc """
  Uploads a file, binary/iodata value, or stream to `key`.

  Options are `:mode`, `:if_rev`, `:autorename`, `:mute`, `:chunk_size`,
  `:session_threshold`, `:verify`, `:skip_unchanged` and `:progress`.
  `:if_rev` performs a conditional update, `:verify` compares Dropbox's
  content hash after upload, and `:skip_unchanged` avoids uploading matching
  file/binary sources. Progress callbacks receive `(transferred, total)`;
  `total` can be `nil` for streams.

  With `:if_rev`, the conditional upload always runs, even when
  `skip_unchanged: true`: a metadata lookup cannot atomically enforce a
  revision precondition. `:if_rev` takes precedence over `:mode`.

  The default is `mode: "add", autorename: true`, which can create another
  file when the path exists. Use `mode: "overwrite"` to replace content,
  or `if_rev: revision` for a conditional update.

  A `{:file, path}` larger than `:session_threshold` can continue after a
  crash or a restart: `:on_checkpoint` receives a `Magpie.UploadCheckpoint`
  as the upload advances, and `:resume` takes the one you saved. See
  `Magpie.Files.upload_file/4` for what is retried and what is verified.
  """
  @spec put(Magpie.Client.t(), binary(), source(), keyword()) ::
          result(Magpie.FileMetadata.t())
          | {:ok, :unchanged, Magpie.FileMetadata.t()}
  def put(client, key, source, opts \\ []) do
    {client, opts} = prepare_put(client, source, opts)
    safely(fn -> do_put(client, key, source, opts) end)
  end

  defp prepare_put(client, source, opts) do
    {client, opts} = prepare(client, opts, :put)
    validate_progress!(opts)
    write_mode(opts)
    unless match?({:file, _}, source), do: Magpie.Options.no_resume!(opts)

    opts =
      if Keyword.has_key?(opts, :if_rev),
        do: Keyword.put(opts, :skip_unchanged, false),
        else: opts

    {client, opts}
  end

  defp do_put(client, key, source, opts, upload \\ &upload_source/4)

  defp do_put(client, key, {:file, path} = source, opts, upload) do
    put_with_hash(client, key, source, opts, upload, fn ->
      Metadata.content_hash(Magpie.Utils.file_stream(path, 65_536))
    end)
  end

  defp do_put(client, key, {:binary, data} = source, opts, upload) do
    put_with_hash(client, key, source, opts, upload, fn ->
      data |> IO.iodata_to_binary() |> Metadata.content_hash()
    end)
  end

  defp do_put(client, key, {:stream, _enumerable} = source, opts, upload) do
    if Keyword.get(opts, :skip_unchanged, false) do
      raise ArgumentError,
            ":skip_unchanged is not supported for streams because they cannot be read twice"
    end

    upload.(client, key, source, Keyword.delete(opts, :skip_unchanged))
  end

  defp do_put(_client, _key, _source, _opts, _upload) do
    raise ArgumentError,
          "expected source to be {:file, path}, {:binary, iodata}, or {:stream, enumerable}, received an unsupported source"
  end

  @doc """
  Like `put/4`, but raises on failure.

  Returns metadata directly after an upload, or `{:unchanged, metadata}` when
  `skip_unchanged: true` finds identical remote content.
  """
  def put!(client, key, source, opts \\ []), do: put(client, key, source, opts) |> unwrap!()

  @doc """
  Downloads `key` into memory and returns its bytes.

  Pass `with_headers: true` to retain the `%{body: body, headers: headers}`
  response shape used by `Magpie.Files.download/2`.
  """
  @spec get(Magpie.Client.t(), binary(), keyword()) :: result(binary() | map())
  def get(client, key, opts \\ []) do
    {client, opts} = prepare(client, opts, :get)

    safely(fn ->
      case Files.download(client, key) do
        {:ok, %{body: body} = response} ->
          if Keyword.get(opts, :with_headers, false), do: {:ok, response}, else: {:ok, body}

        {:error, _} = error ->
          error
      end
    end)
  end

  @doc "Like `get/3`, but returns the bytes directly and raises on failure."
  def get!(client, key, opts \\ []), do: get(client, key, opts) |> unwrap!()

  @doc """
  Streams `key` to a local destination and returns that destination.

  The destination's parent must exist unless `mkdir_p: true` is passed.
  An existing destination is replaced only after Dropbox successfully sends
  the complete response. A `:progress` callback receives
  `(transferred, total)` as bytes arrive; pass the expected byte count as
  `:size` when it is known, otherwise `total` is `nil`.
  """
  @spec download(Magpie.Client.t(), binary(), Path.t(), keyword()) :: result(Path.t())
  def download(client, key, destination, opts \\ []) do
    {client, opts} = prepare(client, opts, :download)
    validate_progress!(opts)

    safely(fn ->
      with :ok <- maybe_create_parent(destination, opts),
           {:ok, %{path: path}} <- Files.download_file(client, key, destination, opts) do
        {:ok, path}
      end
    end)
  end

  @doc "Like `download/4`, but returns the destination directly and raises on failure."
  def download!(client, key, destination, opts \\ []),
    do: download(client, key, destination, opts) |> unwrap!()

  @doc "Deletes a Dropbox file or folder and returns its final metadata."
  def delete(client, key, opts \\ []) do
    {client, opts} = prepare(client, opts, :delete)
    safely(fn -> Files.delete_folder(client, key, option_map(opts, [:parent_rev])) end)
  end

  @doc "Like `delete/3`, but returns metadata directly and raises on failure."
  def delete!(client, key, opts \\ []), do: delete(client, key, opts) |> unwrap!()

  @doc "Returns `true`, `false` for a missing key, or an error tuple for other failures."
  @spec exists?(Magpie.Client.t(), binary(), keyword()) :: boolean() | {:error, Exception.t()}
  def exists?(client, key, opts \\ []) do
    case stat(client, key, opts) do
      {:ok, _metadata} -> true
      {:error, %Error{} = error} -> if Error.not_found?(error), do: false, else: {:error, error}
      {:error, _} = error -> error
    end
  end

  @doc "Returns typed Dropbox metadata for `key`."
  def stat(client, key, opts \\ []) do
    {client, opts} = prepare(client, opts, :stat)

    safely(fn ->
      Files.get_metadata(
        client,
        key,
        Keyword.get(opts, :include_media_info, false),
        Keyword.get(opts, :include_deleted, false),
        Keyword.get(opts, :include_has_explicit_shared_members, false)
      )
    end)
  end

  @doc "Like `stat/3`, but returns metadata directly and raises on failure."
  def stat!(client, key, opts \\ []), do: stat(client, key, opts) |> unwrap!()

  @doc """
  Returns all entries below `prefix`, following every cursor page.

  Unlike the lazy `stream/3`, this eager convenience returns Dropbox API and
  Req transport failures as `{:error, exception}`. This lets background jobs
  handle a failed listing without crashing the worker.
  """
  @spec list(Magpie.Client.t(), binary(), keyword()) ::
          {:ok, [Magpie.Metadata.t()]} | {:error, Exception.t()}
  def list(client, prefix \\ "", opts \\ []) do
    safely(fn -> {:ok, client |> stream(prefix, opts) |> Enum.to_list()} end)
  end

  @doc """
  Fetches one bounded listing page as `{:ok, %Magpie.ListPage{}}`.

  Accepts the same options as `list/3` (`:recursive`, `:include_deleted`,
  `:limit`, other listing flags and `request: [...]`). Dropbox's limit is
  a hint, not a guaranteed page size. No subsequent page is fetched.
  Save the returned cursor only after successfully applying the whole page,
  including empty pages. See the [incremental guide](incremental.md).

  API failures return `Magpie.Error`; transport failures and execution budgets
  retain their existing exception types. Invalid options raise `ArgumentError`.
  """
  @spec list_page(Magpie.Client.t(), binary(), keyword()) ::
          {:ok, Magpie.ListPage.t()} | {:error, Exception.t()}
  def list_page(client, prefix \\ "", opts \\ []) do
    {client, opts} = prepare(client, opts, :list)

    safely(fn -> ListFolder.list_folder(client, prefix, option_map(opts)) end)
    |> Magpie.ListPage.from_result()
  end

  @doc """
  Fetches one page from a saved cursor, including changes after the final page.

  Only `request: [...]` is accepted; the opaque cursor retains the original
  listing settings. Use it with the same account and namespace. Empty or
  non-binary cursors raise `ArgumentError` before I/O.

  Returns `{:ok, %Magpie.ListPage{}}` or `{:error, exception}`. Dropbox's 409
  `reset` becomes `%Magpie.CursorError{reason: :reset, rebuild_required: true}`
  with the original API error in `:error`. A missing folder (`path`) and other
  API errors remain `Magpie.Error`; HTTP 400 errors are not guessed to be resets.
  Never silently restarts a listing or persists a checkpoint.
  """
  @spec continue_list(Magpie.Client.t(), binary(), keyword()) ::
          {:ok, Magpie.ListPage.t()} | {:error, Exception.t()}
  def continue_list(client, cursor, opts \\ []) do
    unless is_binary(cursor) and byte_size(cursor) > 0,
      do: raise(ArgumentError, "expected a non-empty cursor")

    {client, _opts} = prepare(client, opts, :continue_list)

    safely(fn -> ListFolder.list_folder_continue(client, cursor) end)
    |> Magpie.ListPage.from_result()
  end

  @doc "Like `list/3`, but returns entries directly and raises on failure."
  def list!(client, prefix \\ "", opts \\ []), do: list(client, prefix, opts) |> unwrap!()

  @doc "Returns a lazy stream over every entry below `prefix`."
  @spec stream(Magpie.Client.t(), binary(), keyword()) :: Enumerable.t()
  def stream(client, prefix \\ "", opts \\ []) do
    Magpie.Options.storage!(:list, opts)

    Stream.flat_map([:start], fn _ ->
      {client, opts} = prepare(client, opts, :list)
      ListFolder.stream(client, prefix, option_map(opts))
    end)
  end

  @doc "Returns a temporary direct-download URL for `key`."
  @spec url(Magpie.Client.t(), binary(), keyword()) ::
          {:ok, binary()} | {:error, Exception.t()}
  def url(client, key, opts \\ []) do
    {client, _opts} = prepare(client, opts, :url)

    safely(fn ->
      client
      |> Files.get_temporary_link(key)
      |> link_result()
    end)
  end

  @doc "Like `url/3`, but returns the URL directly and raises on failure."
  def url!(client, key, opts \\ []), do: url(client, key, opts) |> unwrap!()

  @doc "Returns a one-use direct-upload URL for `key`."
  @spec upload_url(Magpie.Client.t(), binary(), keyword()) ::
          {:ok, binary()} | {:error, Exception.t()}
  def upload_url(client, key, opts \\ []) do
    {client, opts} = prepare(client, opts, :upload_url)
    duration = Keyword.get(opts, :duration, 14_400)

    commit = %{
      "path" => key,
      "mode" => write_mode(opts),
      "autorename" => Keyword.get(opts, :autorename, true),
      "mute" => Keyword.get(opts, :mute, false)
    }

    safely(fn ->
      client
      |> Files.get_temporary_upload_link(commit, duration)
      |> link_result()
    end)
  end

  @doc "Like `upload_url/3`, but returns the URL directly and raises on failure."
  def upload_url!(client, key, opts \\ []), do: upload_url(client, key, opts) |> unwrap!()

  @doc "Copies a Dropbox file or folder to `destination`."
  def copy(client, source, destination, opts \\ []) do
    {client, _opts} = prepare(client, opts, :copy)
    safely(fn -> Files.copy(client, source, destination) end)
  end

  @doc "Like `copy/4`, but returns metadata directly and raises on failure."
  def copy!(client, source, destination, opts \\ []),
    do: copy(client, source, destination, opts) |> unwrap!()

  @doc "Moves a Dropbox file or folder to `destination`."
  def move(client, source, destination, opts \\ []) do
    {client, _opts} = prepare(client, opts, :move)
    safely(fn -> Files.move(client, source, destination) end)
  end

  @doc "Like `move/4`, but returns metadata directly and raises on failure."
  def move!(client, source, destination, opts \\ []),
    do: move(client, source, destination, opts) |> unwrap!()

  @doc "Creates a Dropbox folder at `key`."
  def mkdir(client, key, opts \\ []) do
    {client, _opts} = prepare(client, opts, :mkdir)
    safely(fn -> Files.create_folder(client, key) end)
  end

  @doc "Like `mkdir/3`, but returns metadata directly and raises on failure."
  def mkdir!(client, key, opts \\ []), do: mkdir(client, key, opts) |> unwrap!()

  @doc """
  Uploads several `{key, source}` or `{key, source, options}` entries concurrently.

  Results keep input order and each item is isolated as `{key, result}`. Batch
  options are `:max_concurrency`, `:timeout`, `:commit` and a two-argument
  `:on_progress` callback receiving `(key, result)`; remaining options are
  passed to every upload.

  ## Committing the whole batch at once

  Dropbox takes a lock on the account (or shared folder) for every file it
  commits. With the default `commit: :each`, every upload commits by itself,
  so concurrent uploads compete for that lock and Dropbox answers some of them
  with `too_many_write_operations`; Magpie repeats those, at the cost of
  waiting.

  `commit: :batch` avoids the contention: the bytes of every entry are sent
  concurrently into upload sessions, and all files are then committed by a
  single request.

      {:ok, results} =
        Magpie.Storage.put_many(client, entries, commit: :batch, mode: "overwrite")

  Each result is the same as with `commit: :each`, with these differences:

    * files appear in Dropbox together, when the commit runs, and
      `:on_progress` is called for each entry after it;
    * `:timeout` bounds the transfer of one entry's bytes, not the commit;
    * a per-entry `request: [...]` applies to that entry's transfer; the
      commit uses the batch's own `request: [...]`;
    * `:resume` and `:on_checkpoint` are not supported.

  Sending the bytes can be repeated safely after a lost response. The commit
  is repeated only for entries Dropbox reported as not written. When the
  response to the commit itself is lost, every entry in it returns that error,
  since Magpie cannot tell which files were written.
  """
  def put_many(client, entries, opts \\ []) when is_list(entries) do
    Magpie.Options.batch!(:put, opts)
    {commit, opts} = Keyword.pop(opts, :commit, :each)
    common_opts = Keyword.drop(opts, @batch_options)
    if commit == :batch, do: Magpie.Options.no_resume!(common_opts, "without commit: :batch")

    case commit do
      :each ->
        batch(entries, opts, :put, fn entry ->
          {key, source, item_opts} = put_entry(entry)
          {key, put(client, key, source, Keyword.merge(common_opts, item_opts))}
        end)

      :batch ->
        put_many_batch(client, entries, opts, common_opts)
    end
  end

  defp put_many_batch(client, entries, opts, common_opts) do
    callback = progress_callback(opts)
    {commit_client, _opts} = prepare(client, Keyword.take(common_opts, [:request]), :put)

    {:ok, staged} =
      batch(entries, Keyword.delete(opts, :on_progress), :put, fn entry ->
        {key, source, item_opts} = put_entry(entry)
        {key, stage(client, key, source, Keyword.merge(common_opts, item_opts))}
      end)

    results = commit_staged(commit_client, staged)
    if callback, do: Enum.each(results, fn {key, result} -> callback.(key, result) end)
    {:ok, results}
  end

  # Sends one entry's bytes into a closed upload session. Entries that need no
  # commit (unchanged content, failures) already carry their final result.
  defp stage(client, key, source, opts) do
    Magpie.Options.no_resume!(opts, "without commit: :batch")
    {client, opts} = prepare_put(client, source, opts)

    safely(fn ->
      do_put(client, key, source, opts, fn client, key, source, opts ->
        with {:ok, session} <- Files.stage_upload(client, key, source, opts) do
          entry = %{
            "cursor" => %{"session_id" => session.session_id, "offset" => session.offset},
            "commit" => Files.commit_info(key, opts)
          }

          {:staged, %{key: key, entry: entry, content_hash: session.content_hash}}
        end
      end)
    end)
  end

  defp commit_staged(client, staged) do
    indexed = Enum.with_index(staged)

    committed =
      for({{_key, {:staged, item}}, index} <- indexed, do: {index, item})
      |> Enum.chunk_every(@finish_batch_limit)
      |> Enum.flat_map(&commit_chunk(client, &1, 0))
      |> Map.new()

    Enum.map(indexed, fn
      {{key, {:staged, _item}}, index} -> {key, Map.fetch!(committed, index)}
      {{key, result}, _index} -> {key, result}
    end)
  end

  # One commit request at a time: Dropbox runs a batch under a single lock,
  # and two batches for the same account would compete for it.
  defp commit_chunk(client, items, round) do
    entries = Enum.map(items, fn {_index, item} -> item.entry end)

    case safely(fn -> finish_batch(client, entries) end) do
      {:ok, outcomes} when length(outcomes) == length(items) ->
        results =
          Enum.zip_with(items, outcomes, fn {index, item}, outcome ->
            {index, item, batch_outcome(outcome, item)}
          end)

        {refused, settled} =
          Enum.split_with(results, fn {_index, _item, result} ->
            match?({:error, %Error{}}, result) and
              Error.too_many_write_operations?(elem(result, 1))
          end)

        settled(settled) ++ commit_refused(client, refused, round)

      {:ok, outcomes} ->
        error = %Error{status: 200, body: %{"entries" => outcomes}, endpoint: @finish_batch}
        Enum.map(items, fn {index, _item} -> {index, {:error, error}} end)

      {:error, error} ->
        Enum.map(items, fn {index, _item} -> {index, {:error, error}} end)
    end
  end

  defp settled(results), do: Enum.map(results, fn {index, _item, result} -> {index, result} end)

  defp commit_refused(_client, [], _round), do: []

  # Dropbox did not write these entries and their sessions still hold the
  # bytes, so only the commit is repeated.
  defp commit_refused(client, [{_index, _item, {:error, error}} | _] = refused, round) do
    case Retry.pause(client, @finish_batch, error, round) do
      :ok ->
        refused
        |> Enum.map(fn {index, item, _result} -> {index, item} end)
        |> then(&commit_chunk(client, &1, round + 1))

      :halt ->
        settled(refused)
    end
  end

  defp finish_batch(client, entries) do
    result =
      Retry.run(client, @finish_batch, :rejected, fn _retries ->
        UploadSession.finish_batch(client, entries)
      end)

    case result do
      {:ok, %{"entries" => outcomes}} when is_list(outcomes) -> {:ok, outcomes}
      {:ok, other} -> {:error, %Error{status: 200, body: other, endpoint: @finish_batch}}
      {:error, _} = error -> error
    end
  end

  defp batch_outcome(%{".tag" => "success"} = entry, item) do
    metadata = entry |> Map.delete(".tag") |> Metadata.decode(:file)

    case {item.content_hash, metadata} do
      {nil, _} ->
        {:ok, metadata}

      {expected, %Magpie.FileMetadata{content_hash: expected}} ->
        {:ok, metadata}

      {expected, %Magpie.FileMetadata{content_hash: actual}} ->
        {:error, %Magpie.IntegrityError{path: item.key, expected: expected, actual: actual}}
    end
  end

  defp batch_outcome(%{".tag" => "failure", "failure" => failure}, _item),
    do: {:error, Error.from_failure(failure, @finish_batch)}

  defp batch_outcome(other, _item),
    do: {:error, %Error{status: 200, body: other, endpoint: @finish_batch}}

  @doc """
  Deletes several keys concurrently while preserving input order and isolating failures.

  Accepts the same batch options as `put_many/3`; remaining options are
  passed to every deletion.
  """
  def delete_many(client, keys, opts \\ []) when is_list(keys) do
    Magpie.Options.batch!(:delete, opts)
    delete_opts = Keyword.drop(opts, @batch_options)
    batch(keys, opts, :delete, fn key -> {key, delete(client, key, delete_opts)} end)
  end

  defp put_with_hash(client, key, source, opts, upload, hash_fun) do
    needs_hash = Keyword.get(opts, :verify, false) or Keyword.get(opts, :skip_unchanged, false)
    expected_hash = if needs_hash, do: hash_fun.()

    case maybe_unchanged(client, key, expected_hash, opts) do
      {:unchanged, metadata} ->
        {:ok, :unchanged, metadata}

      :upload ->
        opts =
          if Keyword.get(opts, :verify, false),
            do: Keyword.put(opts, :expected_hash, expected_hash),
            else: opts

        upload.(client, key, source, Keyword.delete(opts, :skip_unchanged))

      {:error, _} = error ->
        error
    end
  end

  defp maybe_unchanged(client, key, hash, opts) do
    if Keyword.get(opts, :skip_unchanged, false) do
      case Files.get_metadata(client, key) do
        {:ok, %Magpie.FileMetadata{content_hash: ^hash} = metadata} ->
          {:unchanged, metadata}

        {:ok, _metadata} ->
          :upload

        {:error, %Error{} = error} ->
          if Error.not_found?(error), do: :upload, else: {:error, error}
      end
    else
      :upload
    end
  end

  defp upload_source(client, key, {:file, path}, opts),
    do: Files.upload_file(client, key, path, opts)

  defp upload_source(client, key, {:binary, data}, opts),
    do: Files.upload_data(client, key, data, opts)

  defp upload_source(client, key, {:stream, enumerable}, opts),
    do: Files.upload_stream(client, key, enumerable, opts)

  defp put_entry({key, source}), do: {key, source, []}
  defp put_entry({key, source, opts}) when is_list(opts), do: {key, source, opts}

  defp put_entry(_entry) do
    raise ArgumentError,
          "expected a batch entry to be {key, source} or {key, source, options}, received an unsupported entry"
  end

  defp batch(items, opts, operation, fun) do
    task_opts = [
      ordered: true,
      max_concurrency: Keyword.get(opts, :max_concurrency, System.schedulers_online()),
      timeout: Keyword.get(opts, :timeout, :infinity),
      on_timeout: :kill_task
    ]

    callback = progress_callback(opts)

    results =
      items
      |> Task.async_stream(fn item -> isolated(fun, item) end, task_opts)
      |> Enum.zip(items)
      |> Enum.map(fn {task_result, item} ->
        {key, result} = batch_result(task_result, operation, batch_key(item))
        if callback, do: callback.(key, result)
        {key, result}
      end)

    {:ok, results}
  end

  defp isolated(fun, item) do
    fun.(item)
  rescue
    error -> {batch_key(item), {:error, error}}
  catch
    kind, reason ->
      {batch_key(item),
       {:error,
        %Magpie.BatchError{operation: :worker, key: batch_key(item), reason: {kind, reason}}}}
  end

  defp batch_result({:ok, {key, result}}, _operation, _fallback_key), do: {key, result}

  defp batch_result({:exit, reason}, operation, key),
    do: {key, {:error, %Magpie.BatchError{operation: operation, key: key, reason: reason}}}

  defp batch_key({key, _source}), do: key
  defp batch_key({key, _source, _opts}), do: key
  defp batch_key(key), do: key

  defp progress_callback(opts) do
    case Keyword.get(opts, :on_progress) do
      nil ->
        nil

      callback when is_function(callback, 2) ->
        callback

      callback ->
        raise ArgumentError,
              ":on_progress must be a two-argument function, got: #{inspect(callback)}"
    end
  end

  defp validate_progress!(opts) do
    case Keyword.get(opts, :progress) do
      nil ->
        :ok

      callback when is_function(callback, 2) ->
        :ok

      callback ->
        raise ArgumentError,
              ":progress must be a two-argument function, got: #{inspect(callback)}"
    end
  end

  defp write_mode(opts), do: Magpie.Options.write_mode(opts)

  defp prepare(client, opts, operation) do
    Magpie.Options.storage!(operation, opts)
    {request, opts} = Keyword.pop(opts, :request, [])
    client = client |> Magpie.Client.with_options(request) |> Magpie.Client.begin_operation()
    {client, opts}
  end

  defp link_result({:ok, %{"link" => link}}), do: {:ok, link}
  defp link_result({:error, _} = error), do: error

  defp maybe_create_parent(destination, opts) do
    if Keyword.get(opts, :mkdir_p, false) do
      destination |> Path.dirname() |> File.mkdir_p()
    else
      :ok
    end
  end

  defp option_map(opts, allowed \\ :all)

  defp option_map(opts, :all), do: Map.new(opts, fn {key, value} -> {to_string(key), value} end)

  defp option_map(opts, allowed) do
    opts
    |> Keyword.take(allowed)
    |> option_map()
  end

  defp safely(fun) do
    fun.()
  rescue
    error in [Error, Magpie.TimeoutError, Req.TransportError, Req.HTTPError, File.Error] ->
      {:error, error}
  end

  defp unwrap!({:ok, :unchanged, value}), do: {:unchanged, value}
  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, error}) when is_exception(error), do: raise(error)
  defp unwrap!({:error, reason}), do: raise("Magpie storage operation failed: #{inspect(reason)}")
end
