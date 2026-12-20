defmodule Magpie.DropboxIntegrationTest do
  use ExUnit.Case, async: false
  @moduletag :dropbox
  @moduletag timeout: 120_000

  alias Magpie.{Client, FileMetadata, Storage}

  setup do
    # Use a test account: this test creates and deletes files.
    token = System.fetch_env!("MAGPIE_TEST_DROPBOX_TOKEN")
    client = Client.new(token, req_options: [plug: nil], retry: false, timeout: 30_000)
    id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = "/magpie-integration-#{id}"
    assert {:ok, _} = Storage.mkdir(client, root)
    on_exit(fn -> assert {:ok, _} = Storage.delete(client, root) end)
    %{client: client, root: root}
  end

  @tag :tmp_dir
  test "storage contract against a dedicated Dropbox account", %{
    client: client,
    root: root,
    tmp_dir: dir
  } do
    path = root <> "/sample.txt"

    assert {:ok, %FileMetadata{rev: rev}} =
             Storage.put(client, path, {:binary, "first"},
               mode: "overwrite",
               autorename: false,
               verify: true
             )

    assert {:ok, "first"} = Storage.get(client, path)

    assert {:ok, %FileMetadata{}} =
             Storage.put(client, path, {:binary, "second"}, if_rev: rev, verify: true)

    assert {:error, error} = Storage.put(client, path, {:binary, "stale"}, if_rev: rev)
    assert Magpie.Error.conflict?(error)
    # A one-entry page makes the listing use a continuation cursor.
    assert {:ok, _} = Storage.put(client, root <> "/other.txt", {:binary, "other"})
    assert {:ok, entries} = Storage.list(client, root, limit: 1)
    assert Enum.sort(Enum.map(entries, & &1.name)) == ["other.txt", "sample.txt"]
    destination = Path.join(dir, "download.txt")
    assert {:ok, ^destination} = Storage.download(client, path, destination)
    assert File.read!(destination) == "second"
  end

  @tag :tmp_dir
  test "a batch is committed by one request", %{client: client, root: root, tmp_dir: dir} do
    local = Path.join(dir, "chunks.bin")
    # An exact multiple of the chunk size: the session closes with a full chunk.
    File.write!(local, :crypto.strong_rand_bytes(300_000))

    assert {:ok,
            [
              {_, {:ok, %FileMetadata{size: 5}}},
              {_, {:ok, %FileMetadata{size: 300_000}}},
              {_, {:ok, %FileMetadata{size: 4}}},
              {_, {:ok, %FileMetadata{size: 0}}}
            ]} =
             Storage.put_many(
               client,
               [
                 {root <> "/batch/small.txt", {:binary, "small"}},
                 {root <> "/batch/chunks.bin", {:file, local}},
                 {root <> "/batch/stream.txt", {:stream, ["st", "re"]}},
                 {root <> "/batch/empty", {:stream, []}}
               ],
               commit: :batch,
               verify: true,
               chunk_size: 100_000
             )

    assert {:ok, "small"} = Storage.get(client, root <> "/batch/small.txt")

    # A second batch to the same paths reports each conflict on its own entry.
    assert {:ok, [{_, {:error, conflict}}, {_, {:ok, %FileMetadata{}}}]} =
             Storage.put_many(
               client,
               [
                 {root <> "/batch/small.txt", {:binary, "other"}, autorename: false},
                 {root <> "/batch/new.txt", {:binary, "new"}}
               ],
               commit: :batch
             )

    assert Magpie.Error.conflict?(conflict)
  end

  @tag :tmp_dir
  test "an interrupted upload resumes from its checkpoint", %{
    client: client,
    root: root,
    tmp_dir: dir
  } do
    local = Path.join(dir, "resumable.bin")
    File.write!(local, :crypto.strong_rand_bytes(350_000))
    path = root <> "/resumable.bin"
    opts = [session_threshold: 1, chunk_size: 100_000, autorename: false]
    test_pid = self()

    # The process dies after the second chunk is stored and checkpointed.
    assert catch_throw(
             Storage.put(
               client,
               path,
               {:file, local},
               opts ++
                 [
                   on_checkpoint: fn checkpoint ->
                     send(test_pid, {:checkpoint, checkpoint})
                     if checkpoint.offset == 200_000, do: throw(:crashed)
                   end
                 ]
             )
           ) == :crashed

    assert_received {:checkpoint, %Magpie.UploadCheckpoint{offset: 200_000} = checkpoint}
    assert {:error, _} = Storage.stat(client, path)

    saved = checkpoint |> Magpie.UploadCheckpoint.dump() |> Magpie.UploadCheckpoint.load()

    # Resuming verifies the committed content against the whole local file.
    assert {:ok, %FileMetadata{size: 350_000}} =
             Storage.put(client, path, {:file, local}, opts ++ [resume: saved])

    # The session is closed now: the same checkpoint finds the committed file.
    assert {:ok, %FileMetadata{size: 350_000}} =
             Storage.put(client, path, {:file, local}, opts ++ [resume: saved])

    assert {:ok, [%FileMetadata{}]} =
             Storage.list(client, root)
             |> then(fn {:ok, entries} ->
               {:ok, Enum.filter(entries, &(&1.name == "resumable.bin"))}
             end)
  end
end
