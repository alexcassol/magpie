defmodule Magpie.ReliableUploadsTest do
  @moduledoc """
  Upload sessions that survive lost responses and restarts, and batches
  committed by a single request.
  """
  use ExUnit.Case, async: true

  alias Magpie.Client
  alias Magpie.Error
  alias Magpie.FileMetadata
  alias Magpie.Files
  alias Magpie.IntegrityError
  alias Magpie.Metadata
  alias Magpie.Storage
  alias Magpie.UploadCheckpoint

  @client Client.new("fake-token", retry: [delay: 0])
  @session [session_threshold: 1, chunk_size: 5]

  @start "/2/files/upload_session/start"
  @append "/2/files/upload_session/append_v2"
  @finish "/2/files/upload_session/finish"
  @finish_batch "/2/files/upload_session/finish_batch_v2"

  # Routes every request to `respond.(path, arg, body, nth)`, where `nth`
  # counts the requests already made to that path, and records each call.
  defp script(respond) do
    {:ok, log} = Agent.start_link(fn -> [] end)

    Req.Test.stub(Magpie, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      arg =
        case Plug.Conn.get_req_header(conn, "dropbox-api-arg") do
          [arg] -> Jason.decode!(arg)
          [] -> if body == "", do: %{}, else: Jason.decode!(body)
        end

      nth =
        Agent.get_and_update(log, fn calls ->
          {Enum.count(calls, &(elem(&1, 0) == conn.request_path)),
           calls ++ [{conn.request_path, arg, body}]}
        end)

      case respond.(conn.request_path, arg, body, nth) do
        :timeout -> Req.Test.transport_error(conn, :timeout)
        {status, json} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
        json -> Req.Test.json(conn, json)
      end
    end)

    log
  end

  defp calls(log, path), do: log |> Agent.get(& &1) |> Enum.filter(&(elem(&1, 0) == path))
  defp paths(log), do: log |> Agent.get(& &1) |> Enum.map(&elem(&1, 0))

  defp incorrect_offset(correct),
    do:
      {409,
       %{
         "error_summary" => "incorrect_offset/..",
         "error" => %{".tag" => "incorrect_offset", "correct_offset" => correct}
       }}

  defp session_error(tag),
    do: {409, %{"error_summary" => "#{tag}/..", "error" => %{".tag" => tag}}}

  defp too_many_writes,
    do:
      {429,
       %{
         "error_summary" => "too_many_write_operations/..",
         "error" => %{"reason" => %{".tag" => "too_many_write_operations"}}
       }}

  defp local_file(dir, content) do
    path = Path.join(dir, "big.bin")
    File.write!(path, content)
    path
  end

  defp file_metadata(name, content),
    do: %{"name" => name, "content_hash" => Metadata.content_hash(content)}

  describe "a chunk whose response was lost" do
    @tag :tmp_dir
    test "is recognised by the session offset instead of being stored twice", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          # The first chunk reached Dropbox, the answer did not reach us.
          @append, %{"cursor" => %{"offset" => 0}}, _, 0 -> :timeout
          @append, %{"cursor" => %{"offset" => 0}}, _, 1 -> incorrect_offset(5)
          @append, _, _, _ -> nil
          @finish, _, _, _ -> %{"name" => "big.bin"}
        end)

      assert {:ok, %FileMetadata{name: "big.bin"}} =
               Files.upload_file(@client, "/big.bin", local, @session)

      assert [
               {_, %{"cursor" => %{"offset" => 0}}, "01234"},
               {_, %{"cursor" => %{"offset" => 0}}, "01234"},
               {_, %{"cursor" => %{"offset" => 5}}, "56789"}
             ] = calls(log, @append)

      assert [{_, %{"cursor" => %{"offset" => 10}}, "AB"}] = calls(log, @finish)
    end

    @tag :tmp_dir
    test "is sent again when it never arrived", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, 0 -> :timeout
          @append, _, _, _ -> nil
          @finish, _, _, _ -> %{"name" => "big.bin"}
        end)

      assert {:ok, %FileMetadata{}} = Files.upload_file(@client, "/big.bin", local, @session)
      assert length(calls(log, @append)) == 3
    end

    @tag :tmp_dir
    test "fails when Dropbox expects an offset the upload cannot explain", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, 0 -> :timeout
          @append, _, _, 1 -> incorrect_offset(3)
        end)

      assert {:error, %Error{} = error} = Files.upload_file(@client, "/big.bin", local, @session)
      assert Error.correct_offset(error) == 3
      assert calls(log, @finish) == []
    end

    @tag :tmp_dir
    test "an offset mismatch on the first attempt is never taken for success", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, _ -> incorrect_offset(5)
        end)

      assert {:error, %Error{}} = Files.upload_file(@client, "/big.bin", local, @session)
      assert length(calls(log, @append)) == 1
    end

    @tag :tmp_dir
    test "is not retried when the client disables retries", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")
      client = Client.new("fake-token", retry: false)

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, _ -> :timeout
        end)

      assert_raise Req.TransportError, fn ->
        Files.upload_file(client, "/big.bin", local, @session)
      end

      assert length(calls(log, @append)) == 1
    end

    @tag :tmp_dir
    test "stops after the configured number of retries", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")
      client = Client.new("fake-token", retry: [delay: 0, max_retries: 2])

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, _ -> {503, %{"error_summary" => "unavailable/.."}}
        end)

      assert {:error, %Error{status: 503}} =
               Files.upload_file(client, "/big.bin", local, @session)

      assert length(calls(log, @append)) == 3
    end

    @tag :tmp_dir
    test "reports each retry through Telemetry", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")
      handler = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler,
        [:magpie, :request, :retry],
        fn _event, measurements, metadata, _ ->
          send(test_pid, {:retry, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      script(fn
        @start, _, _, _ -> %{"session_id" => "s1"}
        @append, _, _, 0 -> :timeout
        @append, _, _, _ -> nil
        @finish, _, _, _ -> %{"name" => "big.bin"}
      end)

      assert {:ok, _} = Files.upload_file(@client, "/big.bin", local, @session)

      assert_received {:retry, %{retry_count: 1, delay: 0},
                       %{
                         endpoint: "/files/upload_session/append_v2",
                         exception: %Req.TransportError{}
                       }}
    end
  end

  describe "committing a file" do
    @tag :tmp_dir
    test "is repeated when Dropbox refused it for write contention", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, _ -> nil
          @finish, _, _, 0 -> too_many_writes()
          @finish, _, _, _ -> %{"name" => "big.bin"}
        end)

      assert {:ok, %FileMetadata{}} = Files.upload_file(@client, "/big.bin", local, @session)
      assert length(calls(log, @finish)) == 2
    end

    @tag :tmp_dir
    test "drops the tail when the refused commit already stored it", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, _ -> nil
          @finish, _, _, 0 -> too_many_writes()
          @finish, _, _, 1 -> {409, lookup_failed(12)}
          @finish, _, _, _ -> %{"name" => "big.bin"}
        end)

      assert {:ok, %FileMetadata{}} = Files.upload_file(@client, "/big.bin", local, @session)

      assert [
               {_, %{"cursor" => %{"offset" => 10}}, "AB"},
               {_, %{"cursor" => %{"offset" => 10}}, "AB"},
               {_, %{"cursor" => %{"offset" => 12}}, ""}
             ] = calls(log, @finish)
    end

    @tag :tmp_dir
    test "is never repeated after a lost response", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      log =
        script(fn
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, _ -> nil
          @finish, _, _, _ -> :timeout
        end)

      assert {:error, %Req.TransportError{}} =
               Storage.put(@client, "/big.bin", {:file, local}, @session)

      assert length(calls(log, @finish)) == 1
    end

    test "in a single request is repeated only when Dropbox refused the write" do
      log =
        script(fn
          "/2/files/upload", _, _, 0 ->
            {409,
             %{
               "error_summary" => "path/too_many_write_operations/..",
               "error" => %{".tag" => "path", "path" => %{".tag" => "too_many_write_operations"}}
             }}

          "/2/files/upload", _, _, _ ->
            %{"name" => "a.txt"}
        end)

      assert {:ok, %FileMetadata{name: "a.txt"}} = Storage.put(@client, "/a.txt", {:binary, "a"})
      assert length(calls(log, "/2/files/upload")) == 2

      log =
        script(fn "/2/files/upload", _, _, _ -> {503, %{"error_summary" => "unavailable"}} end)

      assert {:error, %Error{status: 503}} = Storage.put(@client, "/a.txt", {:binary, "a"})
      assert length(calls(log, "/2/files/upload")) == 1
    end

    defp lookup_failed(correct),
      do: %{
        "error_summary" => "lookup_failed/incorrect_offset/..",
        "error" => %{
          ".tag" => "lookup_failed",
          "lookup_failed" => %{".tag" => "incorrect_offset", "correct_offset" => correct}
        }
      }
  end

  describe "resuming a file upload" do
    @tag :tmp_dir
    test "checkpoints follow the bytes Dropbox holds", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")
      test_pid = self()

      script(fn
        @start, _, _, _ -> %{"session_id" => "s1"}
        @append, _, _, _ -> nil
        @finish, _, _, _ -> %{"name" => "big.bin"}
      end)

      assert {:ok, _} =
               Storage.put(
                 @client,
                 "/big.bin",
                 {:file, local},
                 @session ++ [on_checkpoint: &send(test_pid, {:checkpoint, &1})]
               )

      assert_received {:checkpoint, %UploadCheckpoint{session_id: "s1", offset: 0}}
      assert_received {:checkpoint, %UploadCheckpoint{offset: 5}}

      assert_received {:checkpoint,
                       %UploadCheckpoint{offset: 10, path: "/big.bin", size: 12} = checkpoint}

      refute_received {:checkpoint, _}

      saved = checkpoint |> UploadCheckpoint.dump() |> Jason.encode!() |> Jason.decode!()
      assert UploadCheckpoint.load(saved) == checkpoint
    end

    @tag :tmp_dir
    test "continues from the checkpoint and verifies the whole file", %{tmp_dir: dir} do
      content = "0123456789AB"
      local = local_file(dir, content)

      log =
        script(fn
          @append, _, _, _ -> nil
          @finish, _, _, _ -> file_metadata("big.bin", content)
        end)

      assert {:ok, %FileMetadata{name: "big.bin"}} =
               Files.upload_file(
                 @client,
                 "/big.bin",
                 local,
                 @session ++ [resume: checkpoint(local, "/big.bin", 5)]
               )

      assert paths(log) == [@append, @finish]

      assert [{_, %{"cursor" => %{"session_id" => "old", "offset" => 5}}, "56789"}] =
               calls(log, @append)

      assert [{_, %{"cursor" => %{"offset" => 10}}, "AB"}] = calls(log, @finish)
    end

    @tag :tmp_dir
    test "reports content that does not match the local file", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")

      script(fn
        @append, _, _, _ -> nil
        @finish, _, _, _ -> file_metadata("big.bin", "something else")
      end)

      opts = @session ++ [resume: checkpoint(local, "/big.bin", 5)]

      assert {:error, %IntegrityError{path: "/big.bin"}} =
               Files.upload_file(@client, "/big.bin", local, opts)

      assert {:ok, %FileMetadata{}} =
               Files.upload_file(@client, "/big.bin", local, opts ++ [verify: false])
    end

    @tag :tmp_dir
    test "moves to the offset Dropbox reports when the checkpoint is behind", %{tmp_dir: dir} do
      content = "0123456789AB"
      local = local_file(dir, content)

      log =
        script(fn
          @append, %{"cursor" => %{"offset" => 0}}, _, _ -> incorrect_offset(10)
          @finish, _, _, _ -> file_metadata("big.bin", content)
        end)

      assert {:ok, %FileMetadata{}} =
               Files.upload_file(
                 @client,
                 "/big.bin",
                 local,
                 @session ++ [resume: checkpoint(local, "/big.bin", 0)]
               )

      assert [{_, %{"cursor" => %{"offset" => 10}}, "AB"}] = calls(log, @finish)
    end

    @tag :tmp_dir
    test "starts over when the session has expired", %{tmp_dir: dir} do
      content = "0123456789AB"
      local = local_file(dir, content)

      log =
        script(fn
          @append, %{"cursor" => %{"session_id" => "old"}}, _, _ -> session_error("not_found")
          @start, _, _, _ -> %{"session_id" => "new"}
          @append, _, _, _ -> nil
          @finish, _, _, _ -> file_metadata("big.bin", content)
        end)

      assert {:ok, %FileMetadata{}} =
               Files.upload_file(
                 @client,
                 "/big.bin",
                 local,
                 @session ++ [resume: checkpoint(local, "/big.bin", 5)]
               )

      assert [{_, %{"cursor" => %{"session_id" => "new", "offset" => 10}}, "AB"}] =
               calls(log, @finish)
    end

    @tag :tmp_dir
    test "starts over when the local file changed or the destination differs", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789AB")
      stale = %{checkpoint(local, "/big.bin", 5) | mtime: 1}
      elsewhere = checkpoint(local, "/other.bin", 5)

      for checkpoint <- [stale, elsewhere] do
        log =
          script(fn
            @start, _, _, _ -> %{"session_id" => "new"}
            @append, %{"cursor" => %{"session_id" => "new"}}, _, _ -> nil
            @finish, _, _, _ -> %{"name" => "big.bin"}
          end)

        assert {:ok, %FileMetadata{}} =
                 Files.upload_file(@client, "/big.bin", local, @session ++ [resume: checkpoint])

        assert hd(paths(log)) == @start
      end
    end

    @tag :tmp_dir
    test "returns the committed file when an earlier commit did reach Dropbox", %{tmp_dir: dir} do
      content = "0123456789AB"
      local = local_file(dir, content)

      log =
        script(fn
          @finish, _, _, _ ->
            {409,
             %{
               "error_summary" => "lookup_failed/closed/..",
               "error" => %{".tag" => "lookup_failed", "lookup_failed" => %{".tag" => "closed"}}
             }}

          "/2/files/get_metadata", %{"path" => "/big.bin"}, _, _ ->
            Map.put(file_metadata("big.bin", content), ".tag", "file")
        end)

      assert {:ok, %FileMetadata{name: "big.bin"}} =
               Files.upload_file(
                 @client,
                 "/big.bin",
                 local,
                 @session ++ [resume: checkpoint(local, "/big.bin", 12)]
               )

      assert paths(log) == [@finish, "/2/files/get_metadata"]
    end

    @tag :tmp_dir
    test "uploads again when the closed session left other content behind", %{tmp_dir: dir} do
      content = "0123456789AB"
      local = local_file(dir, content)

      log =
        script(fn
          @append, %{"cursor" => %{"session_id" => "old"}}, _, _ -> session_error("closed")
          "/2/files/get_metadata", _, _, _ -> {409, %{"error_summary" => "path/not_found/.."}}
          @start, _, _, _ -> %{"session_id" => "new"}
          @append, _, _, _ -> nil
          @finish, _, _, _ -> file_metadata("big.bin", content)
        end)

      assert {:ok, %FileMetadata{}} =
               Files.upload_file(
                 @client,
                 "/big.bin",
                 local,
                 @session ++ [resume: checkpoint(local, "/big.bin", 5)]
               )

      assert @start in paths(log)
    end

    test "is only offered for local files, and rejected before any request" do
      Req.Test.stub(Magpie, fn _conn -> flunk("must validate before any request") end)
      callback = fn _checkpoint -> :ok end

      assert_raise ArgumentError, ~r/only supported for/, fn ->
        Storage.put(@client, "/a", {:binary, "a"}, on_checkpoint: callback, skip_unchanged: true)
      end

      assert_raise ArgumentError, ~r/only supported for/, fn ->
        Storage.put(@client, "/a", {:stream, ["a"]}, resume: nil)
      end

      assert_raise ArgumentError, ~r/:resume/, fn ->
        Storage.put(@client, "/a", {:file, "a"}, resume: %{"session_id" => "s"})
      end

      assert_raise ArgumentError, ~r/:on_checkpoint/, fn ->
        Storage.put(@client, "/a", {:file, "a"}, on_checkpoint: fn -> :ok end)
      end
    end

    test "a checkpoint that cannot be loaded is nil, so the upload starts over" do
      assert UploadCheckpoint.load(nil) == nil
      assert UploadCheckpoint.load("s1") == nil
      assert UploadCheckpoint.load(%{"session_id" => "", "offset" => 0}) == nil

      assert UploadCheckpoint.load(%{
               "session_id" => "s",
               "offset" => 9,
               "path" => "/a",
               "size" => 5,
               "mtime" => 1
             }) == nil
    end

    defp checkpoint(local, path, offset) do
      %File.Stat{size: size, mtime: mtime} = File.stat!(local, time: :posix)

      %UploadCheckpoint{session_id: "old", offset: offset, path: path, size: size, mtime: mtime}
    end
  end

  describe "Storage.put_many/3 with commit: :batch" do
    defp success(name, content \\ nil) do
      base = %{".tag" => "success", "name" => name}
      if content, do: Map.put(base, "content_hash", Metadata.content_hash(content)), else: base
    end

    defp failure(error), do: %{".tag" => "failure", "failure" => error}

    defp sessions(path, _arg, body, _nth) when path == @start,
      do: %{"session_id" => "s-" <> body}

    test "sends every entry into a closed session and commits them in one request" do
      test_pid = self()

      log =
        script(fn
          @start, arg, body, nth ->
            sessions(@start, arg, body, nth)

          @append, _, _, _ ->
            nil

          @finish_batch, %{"entries" => entries}, _, _ ->
            %{"entries" => Enum.map(entries, &success(Path.basename(&1["commit"]["path"])))}
        end)

      assert {:ok,
              [
                {"/a.txt", {:ok, %FileMetadata{name: "a.txt"}}},
                {"/b.txt", {:ok, %FileMetadata{name: "b.txt"}}},
                {"/c.txt", {:ok, %FileMetadata{name: "c.txt"}}}
              ]} =
               Storage.put_many(
                 @client,
                 [
                   {"/a.txt", {:binary, "aa"}},
                   {"/b.txt", {:binary, "b"}, mode: "overwrite"},
                   {"/c.txt", {:stream, ["c", "cc"]}}
                 ],
                 commit: :batch,
                 max_concurrency: 1,
                 on_progress: fn key, result -> send(test_pid, {:done, key, result}) end
               )

      assert [
               {_, %{"close" => true}, "aa"},
               {_, %{"close" => true}, "b"},
               {_, %{"close" => false}, ""}
             ] =
               calls(log, @start)

      # The stream's bytes close its session with the final append.
      assert [{_, %{"close" => true, "cursor" => %{"offset" => 0}}, "ccc"}] = calls(log, @append)

      assert [{_, %{"entries" => [first, second, third]}, _}] = calls(log, @finish_batch)

      assert first == %{
               "cursor" => %{"session_id" => "s-aa", "offset" => 2},
               "commit" => %{
                 "path" => "/a.txt",
                 "mode" => "add",
                 "autorename" => true,
                 "mute" => false
               }
             }

      assert second["commit"]["mode"] == "overwrite"
      assert third["cursor"] == %{"session_id" => "s-", "offset" => 3}
      assert calls(log, @finish) == []
      assert calls(log, "/2/files/upload") == []

      assert_received {:done, "/a.txt", {:ok, %FileMetadata{}}}
      assert_received {:done, "/b.txt", {:ok, %FileMetadata{}}}
      assert_received {:done, "/c.txt", {:ok, %FileMetadata{}}}
    end

    @tag :tmp_dir
    test "streams large entries in chunks and closes with real bytes", %{tmp_dir: dir} do
      local = local_file(dir, "0123456789")

      log =
        script(fn
          @start, _, _, nth ->
            %{"session_id" => "s#{nth}"}

          @append, _, _, _ ->
            nil

          @finish_batch, %{"entries" => entries}, _, _ ->
            %{"entries" => Enum.map(entries, fn _ -> success("x") end)}
        end)

      assert {:ok, [{"/big.bin", {:ok, _}}, {"/empty", {:ok, _}}]} =
               Storage.put_many(
                 @client,
                 [{"/big.bin", {:file, local}}, {"/empty", {:stream, []}}],
                 commit: :batch,
                 chunk_size: 5,
                 max_concurrency: 1
               )

      # A size that is an exact multiple of the chunk still closes with a chunk.
      assert [
               {_, %{"close" => false, "cursor" => %{"offset" => 0}}, "01234"},
               {_, %{"close" => true, "cursor" => %{"offset" => 5}}, "56789"}
             ] = calls(log, @append)

      # An empty stream is committed from a closed empty session.
      assert [
               {_, %{"close" => false}, ""},
               {_, %{"close" => false}, ""},
               {_, %{"close" => true}, ""}
             ] =
               calls(log, @start)

      assert [{_, %{"entries" => [big, empty]}, _}] = calls(log, @finish_batch)
      assert big["cursor"] == %{"session_id" => "s0", "offset" => 10}
      assert empty["cursor"] == %{"session_id" => "s2", "offset" => 0}
    end

    test "keeps each entry's own result" do
      conflict = %{
        ".tag" => "path",
        "path" => %{".tag" => "conflict", "conflict" => %{".tag" => "file"}}
      }

      script(fn
        @start, arg, body, nth -> sessions(@start, arg, body, nth)
        @finish_batch, _, _, _ -> %{"entries" => [success("a.txt"), failure(conflict)]}
      end)

      assert {:ok, [{"/a.txt", {:ok, %FileMetadata{}}}, {"/b.txt", {:error, %Error{} = error}}]} =
               Storage.put_many(@client, [{"/a.txt", {:binary, "a"}}, {"/b.txt", {:binary, "b"}}],
                 commit: :batch
               )

      assert Error.conflict?(error)
      assert error.summary == "path/conflict/file/.."
      assert error.endpoint == "/files/upload_session/finish_batch_v2"
    end

    test "commits again only the entries Dropbox did not write" do
      log =
        script(fn
          @start, arg, body, nth ->
            sessions(@start, arg, body, nth)

          @finish_batch, _, _, 0 ->
            %{
              "entries" => [
                success("a.txt"),
                failure(%{".tag" => "too_many_write_operations"}),
                success("c.txt")
              ]
            }

          @finish_batch, _, _, _ ->
            %{"entries" => [success("b.txt")]}
        end)

      assert {:ok,
              [
                {"/a.txt", {:ok, %FileMetadata{name: "a.txt"}}},
                {"/b.txt", {:ok, %FileMetadata{name: "b.txt"}}},
                {"/c.txt", {:ok, %FileMetadata{name: "c.txt"}}}
              ]} =
               Storage.put_many(
                 @client,
                 [
                   {"/a.txt", {:binary, "a"}},
                   {"/b.txt", {:binary, "b"}},
                   {"/c.txt", {:binary, "c"}}
                 ],
                 commit: :batch
               )

      assert [_, {_, %{"entries" => [%{"commit" => %{"path" => "/b.txt"}}]}, _}] =
               calls(log, @finish_batch)
    end

    test "gives up on a refused entry once retries are exhausted" do
      client = Client.new("fake-token", retry: [delay: 0, max_retries: 1])

      log =
        script(fn
          @start, arg, body, nth ->
            sessions(@start, arg, body, nth)

          @finish_batch, _, _, _ ->
            %{"entries" => [failure(%{".tag" => "too_many_write_operations"})]}
        end)

      assert {:ok, [{"/a.txt", {:error, %Error{} = error}}]} =
               Storage.put_many(client, [{"/a.txt", {:binary, "a"}}], commit: :batch)

      assert Error.too_many_write_operations?(error)
      assert length(calls(log, @finish_batch)) == 2
    end

    test "repeats a commit request Dropbox rate-limited" do
      log =
        script(fn
          @start, arg, body, nth -> sessions(@start, arg, body, nth)
          @finish_batch, _, _, 0 -> too_many_writes()
          @finish_batch, _, _, _ -> %{"entries" => [success("a.txt")]}
        end)

      assert {:ok, [{"/a.txt", {:ok, %FileMetadata{}}}]} =
               Storage.put_many(@client, [{"/a.txt", {:binary, "a"}}], commit: :batch)

      assert length(calls(log, @finish_batch)) == 2
    end

    test "reports a lost commit response on every entry it carried, without repeating it" do
      content = "same"

      log =
        script(fn
          "/2/files/get_metadata", %{"path" => "/same.txt"}, _, _ ->
            Map.put(file_metadata("same.txt", content), ".tag", "file")

          "/2/files/get_metadata", _, _, _ ->
            {409, %{"error_summary" => "path/not_found/.."}}

          @start, arg, body, nth ->
            sessions(@start, arg, body, nth)

          @finish_batch, _, _, _ ->
            :timeout
        end)

      assert {:ok,
              [
                {"/a.txt", {:error, %Req.TransportError{}}},
                {"/same.txt", {:ok, :unchanged, %FileMetadata{}}},
                {"/b.txt", {:error, %Req.TransportError{}}}
              ]} =
               Storage.put_many(
                 @client,
                 [
                   {"/a.txt", {:binary, "a"}},
                   {"/same.txt", {:binary, content}},
                   {"/b.txt", {:binary, "b"}}
                 ],
                 commit: :batch,
                 skip_unchanged: true
               )

      assert length(calls(log, @finish_batch)) == 1
    end

    test "makes no commit request when nothing was staged" do
      log =
        script(fn "/2/files/get_metadata", _, _, _ ->
          Map.put(file_metadata("same.txt", "same"), ".tag", "file")
        end)

      assert {:ok,
              [{"/same.txt", {:ok, :unchanged, %FileMetadata{}}}, {"/gone", {:error, :enoent}}]} =
               Storage.put_many(
                 @client,
                 [
                   {"/same.txt", {:binary, "same"}, skip_unchanged: true},
                   {"/gone", {:file, "no/such/file"}}
                 ],
                 commit: :batch
               )

      assert calls(log, @finish_batch) == []
    end

    test "verifies committed content against what was sent" do
      script(fn
        @start, arg, body, nth ->
          sessions(@start, arg, body, nth)

        @append, _, _, _ ->
          nil

        @finish_batch, _, _, _ ->
          %{"entries" => [success("a.txt", "a"), success("b.txt", "tampered")]}
      end)

      assert {:ok,
              [
                {"/a.txt", {:ok, %FileMetadata{}}},
                {"/b.txt", {:error, %IntegrityError{path: "/b.txt"}}}
              ]} =
               Storage.put_many(
                 @client,
                 [{"/a.txt", {:binary, "a"}}, {"/b.txt", {:stream, ["b"]}}],
                 commit: :batch,
                 verify: true
               )
    end

    test "a chunk whose response was lost is not stored twice while staging" do
      log =
        script(fn
          @start, _, _, 0 -> :timeout
          @start, _, _, _ -> %{"session_id" => "s1"}
          @append, _, _, 0 -> :timeout
          # The closing chunk had arrived: the session is closed already.
          @append, _, _, 1 -> session_error("closed")
          @finish_batch, _, _, _ -> %{"entries" => [success("c.txt")]}
        end)

      assert {:ok, [{"/c.txt", {:ok, %FileMetadata{}}}]} =
               Storage.put_many(@client, [{"/c.txt", {:stream, ["ccc"]}}], commit: :batch)

      assert [{_, %{"entries" => [%{"cursor" => %{"session_id" => "s1", "offset" => 3}}]}, _}] =
               calls(log, @finish_batch)
    end

    test "rejects invalid batch options before any request" do
      Req.Test.stub(Magpie, fn _conn -> flunk("must validate before any request") end)

      assert_raise ArgumentError, ~r/:commit/, fn ->
        Storage.put_many(@client, [{"/a", {:binary, "a"}}], commit: :all)
      end

      assert_raise ArgumentError, ~r/commit: :batch/, fn ->
        Storage.put_many(@client, [{"/a", {:file, "a"}}], commit: :batch, resume: nil)
      end
    end
  end

  describe "Magpie.Error upload helpers" do
    test "too_many_write_operations?/1 covers rate limits, write errors and batch entries" do
      {429, rate_limit} = too_many_writes()
      assert Error.too_many_write_operations?(Error.new(429, rate_limit))

      assert Error.too_many_write_operations?(
               Error.new(409, %{"error_summary" => "path/too_many_write_operations/.."})
             )

      refute Error.too_many_write_operations?(
               Error.new(429, %{"error_summary" => "too_many_requests/.."})
             )

      refute Error.too_many_write_operations?(:timeout)
    end

    test "correct_offset/1 reads append and finish errors alike" do
      {409, append} = incorrect_offset(8)
      assert Error.correct_offset(Error.new(409, append)) == 8
      assert Error.correct_offset(Error.new(409, lookup_failed(16))) == 16
      assert Error.correct_offset(Error.new(409, %{"error_summary" => "path/conflict/.."})) == nil
      assert Error.correct_offset(%Req.TransportError{reason: :timeout}) == nil
    end
  end
end
