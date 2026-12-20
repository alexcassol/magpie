defmodule Magpie.UploadCheckpoint do
  @moduledoc """
  Where a large file upload stands, so it can continue after a crash, a
  deploy or a restart instead of starting over.

  `Magpie.Storage.put/4` and `Magpie.Files.upload_file/4` hand a checkpoint to
  the `:on_checkpoint` callback every time more bytes are safely stored in the
  Dropbox upload session. Save the latest one wherever your application keeps
  state, and pass it back as `:resume`:

      saved = MyApp.Uploads.checkpoint(job_id) |> Magpie.UploadCheckpoint.load()

      Magpie.Storage.put(client, "/Backup/db.dump", {:file, "priv/db.dump"},
        resume: saved,
        on_checkpoint: fn checkpoint ->
          MyApp.Uploads.save_checkpoint(job_id, Magpie.UploadCheckpoint.dump(checkpoint))
        end
      )

  A checkpoint is only used when it still describes the same upload: the same
  Dropbox path and a local file whose size and modification time have not
  changed. Otherwise the upload starts from the beginning. Dropbox keeps an
  upload session for 7 days; an expired one also starts over.

  The `session_id` lets its holder add bytes to the pending upload. Store
  checkpoints with the same care as other application state, and delete one
  once its upload returns.
  """

  @enforce_keys [:session_id, :offset, :path, :size, :mtime]
  defstruct [:session_id, :offset, :path, :size, :mtime]

  @type t :: %__MODULE__{
          session_id: String.t(),
          offset: non_neg_integer(),
          path: String.t(),
          size: non_neg_integer(),
          mtime: integer()
        }

  @doc """
  Turns a checkpoint into a map of strings and integers, ready for JSON or a
  database column.

      iex> checkpoint = %Magpie.UploadCheckpoint{
      ...>   session_id: "s1", offset: 8, path: "/a.bin", size: 20, mtime: 1_700_000_000
      ...> }
      iex> Magpie.UploadCheckpoint.dump(checkpoint)
      %{"session_id" => "s1", "offset" => 8, "path" => "/a.bin", "size" => 20, "mtime" => 1_700_000_000}

  """
  @spec dump(t()) :: %{String.t() => String.t() | integer()}
  def dump(%__MODULE__{} = checkpoint) do
    %{
      "session_id" => checkpoint.session_id,
      "offset" => checkpoint.offset,
      "path" => checkpoint.path,
      "size" => checkpoint.size,
      "mtime" => checkpoint.mtime
    }
  end

  @doc """
  Rebuilds a checkpoint from `dump/1` output. Returns `nil` for `nil` or for
  anything that is not a complete checkpoint, so the result can be passed
  straight to `:resume` — an unusable checkpoint simply starts a new upload.

      iex> Magpie.UploadCheckpoint.load(nil)
      nil

      iex> Magpie.UploadCheckpoint.load(%{"session_id" => "s1"})
      nil

  """
  @spec load(term()) :: t() | nil
  def load(%__MODULE__{} = checkpoint), do: checkpoint

  def load(%{
        "session_id" => session_id,
        "offset" => offset,
        "path" => path,
        "size" => size,
        "mtime" => mtime
      })
      when is_binary(session_id) and session_id != "" and is_binary(path) and
             is_integer(offset) and offset >= 0 and is_integer(size) and offset <= size and
             is_integer(mtime) do
    %__MODULE__{session_id: session_id, offset: offset, path: path, size: size, mtime: mtime}
  end

  def load(_), do: nil

  @doc false
  def matches?(%__MODULE__{} = checkpoint, path, size, mtime) do
    checkpoint.path == path and checkpoint.size == size and checkpoint.mtime == mtime and
      checkpoint.offset <= size
  end
end
