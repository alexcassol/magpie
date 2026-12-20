defmodule Magpie.EdgeCasesTest.BrokenRegistry do
  @moduledoc false
  def register_name(_name, _pid), do: raise("registry is down")
  def whereis_name(_name), do: :undefined
end

defmodule Magpie.EdgeCasesTest.UnreadableBody do
  @moduledoc false
  # A Plug adapter whose request body cannot be read, as when the peer
  # disconnects while the webhook is being received.
  def read_req_body(_state, _opts), do: {:error, :closed}

  def send_resp(state, status, headers, body),
    do: Plug.Adapters.Test.Conn.send_resp(state, status, headers, body)
end

defmodule Magpie.EdgeCasesTest do
  @moduledoc """
  The less travelled paths: failures of secondary requests, defaults nobody
  spells out, malformed answers and the limits of the retry policy.
  """
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Magpie.Client
  alias Magpie.Error
  alias Magpie.FileMetadata
  alias Magpie.Files
  alias Magpie.Retry
  alias Magpie.Storage
  alias Magpie.UploadCheckpoint

  alias Magpie.EdgeCasesTest.BrokenRegistry
  alias Magpie.EdgeCasesTest.UnreadableBody

  @client Client.new("fake-token", retry: [delay: 0])

  # A retry delay function that reports each call and never waits.
  defp delay_for(test_pid, count) do
    send(test_pid, {:delay_for, count})
    0
  end

  defp arg(conn),
    do: conn |> Plug.Conn.get_req_header("dropbox-api-arg") |> hd() |> Jason.decode!()

  defp json_body(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    {Jason.decode!(body), conn}
  end

  defp fail(conn, status, summary),
    do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error_summary" => summary})

  # Answers each request path with the next response of its list, repeating
  # the last one, and reports every request to the test process.
  defp sequence(responses) do
    test_pid = self()
    {:ok, counter} = Agent.start_link(fn -> %{} end)

    Req.Test.stub(Magpie, fn conn ->
      nth =
        Agent.get_and_update(
          counter,
          &{Map.get(&1, conn.request_path, 0),
           Map.update(&1, conn.request_path, 1, fn n -> n + 1 end)}
        )

      send(test_pid, {:request, conn.request_path, nth})
      list = Map.fetch!(responses, conn.request_path)

      case Enum.at(list, nth, List.last(list)) do
        :timeout -> Req.Test.transport_error(conn, :timeout)
        {status, json} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
        json -> Req.Test.json(conn, json)
      end
    end)
  end

  defp requests(path) do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.count(messages, &match?({:request, ^path, _}, &1))
  end

  describe "defaults nobody spells out" do
    @tag :tmp_dir
    test "UploadSession.finish/4 adds without overwriting", %{tmp_dir: dir} do
      local = Path.join(dir, "tail.bin")
      File.write!(local, "tail")

      Req.Test.stub(Magpie, fn conn ->
        assert arg(conn) == %{
                 "cursor" => %{"session_id" => "s1", "offset" => 0},
                 "commit" => %{
                   "path" => "/a.bin",
                   "mode" => "add",
                   "autorename" => true,
                   "mute" => false
                 }
               }

        Req.Test.json(conn, %{"name" => "a.bin"})
      end)

      assert {:ok, %FileMetadata{name: "a.bin"}} =
               Files.UploadSession.finish(@client, "s1", "/a.bin", local)
    end

    @tag :tmp_dir
    test "Files.Paper.update/4 replaces the document", %{tmp_dir: dir} do
      local = Path.join(dir, "doc.md")
      File.write!(local, "# Title")

      Req.Test.stub(Magpie, fn conn ->
        assert conn.request_path == "/2/files/paper/update"

        assert arg(conn) == %{
                 "path" => "/doc.paper",
                 "import_format" => "markdown",
                 "doc_update_policy" => "update"
               }

        Req.Test.json(conn, %{"paper_revision" => 2})
      end)

      assert {:ok, %{"paper_revision" => 2}} = Files.Paper.update(@client, "/doc.paper", local)
    end

    test "Paper.Docs.docs_list/1 lists created docs, newest first" do
      Req.Test.stub(Magpie, fn conn ->
        {body, conn} = json_body(conn)

        assert body == %{
                 "filter_by" => "docs_created",
                 "sort_by" => "modified",
                 "sort_order" => "descending",
                 "limit" => 100
               }

        Req.Test.json(conn, %{"doc_ids" => []})
      end)

      assert {:ok, %{"doc_ids" => []}} = Magpie.Paper.Docs.docs_list(@client)
    end

    test "Files.get_metadata/2 asks for nothing extra" do
      Req.Test.stub(Magpie, fn conn ->
        {body, conn} = json_body(conn)

        assert body == %{
                 "path" => "/a.txt",
                 "include_media_info" => false,
                 "include_deleted" => false,
                 "include_has_explicit_shared_members" => false
               }

        Req.Test.json(conn, %{".tag" => "file", "name" => "a.txt"})
      end)

      assert {:ok, %FileMetadata{name: "a.txt"}} = Files.get_metadata(@client, "/a.txt")
    end
  end

  describe "trailing arguments can be left out one at a time" do
    setup do
      test_pid = self()

      Req.Test.stub(Magpie, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        sent =
          case Plug.Conn.get_req_header(conn, "dropbox-api-arg") do
            [arg] -> Jason.decode!(arg)
            [] -> Jason.decode!(body)
          end

        send(test_pid, {:sent, sent})
        Req.Test.json(conn, %{"name" => "a"})
      end)

      :ok
    end

    @tag :tmp_dir
    test "UploadSession.finish", %{tmp_dir: dir} do
      local = Path.join(dir, "tail.bin")
      File.write!(local, "tail")
      finish = &apply(Files.UploadSession, :finish, [@client, "s1", "/a.bin", local | &1])

      for {given, commit} <- [
            {[4], %{"mode" => "add", "autorename" => true, "mute" => false}},
            {[4, "overwrite"], %{"mode" => "overwrite", "autorename" => true, "mute" => false}},
            {[4, "overwrite", false],
             %{"mode" => "overwrite", "autorename" => false, "mute" => false}}
          ] do
        assert {:ok, %FileMetadata{}} = finish.(given)
        assert_received {:sent, %{"cursor" => %{"offset" => 4}, "commit" => sent}}
        assert sent == Map.put(commit, "path", "/a.bin")
      end
    end

    @tag :tmp_dir
    test "Files.Paper.update", %{tmp_dir: dir} do
      local = Path.join(dir, "doc.html")
      File.write!(local, "<h1>Title</h1>")

      assert {:ok, _} = Files.Paper.update(@client, "/doc.paper", local, "html")
      assert_received {:sent, %{"import_format" => "html", "doc_update_policy" => "update"}}

      assert {:ok, _} = Files.Paper.update(@client, "/doc.paper", local, "html", "overwrite")
      assert_received {:sent, %{"import_format" => "html", "doc_update_policy" => "overwrite"}}
    end

    test "Paper.Docs.docs_list" do
      assert {:ok, _} = Magpie.Paper.Docs.docs_list(@client, "docs_accessed")
      assert_received {:sent, %{"filter_by" => "docs_accessed", "sort_by" => "modified"}}

      assert {:ok, _} = Magpie.Paper.Docs.docs_list(@client, "docs_accessed", "created")
      assert_received {:sent, %{"sort_by" => "created", "sort_order" => "descending"}}

      assert {:ok, _} =
               Magpie.Paper.Docs.docs_list(@client, "docs_accessed", "created", "ascending")

      assert_received {:sent, %{"sort_order" => "ascending", "limit" => 100}}
    end

    test "Files.get_metadata" do
      assert {:ok, _} = Files.get_metadata(@client, "/a.txt", true)
      assert_received {:sent, %{"include_media_info" => true, "include_deleted" => false}}

      assert {:ok, _} = Files.get_metadata(@client, "/a.txt", true, true)

      assert_received {:sent,
                       %{
                         "include_deleted" => true,
                         "include_has_explicit_shared_members" => false
                       }}
    end
  end

  describe "lazy streams fetch the next page with the cursor" do
    defp two_pages(first, continue, key) do
      Req.Test.stub(Magpie, fn conn ->
        {body, conn} = json_body(conn)

        cond do
          conn.request_path == first ->
            Req.Test.json(conn, %{key => [%{"n" => 1}], "cursor" => "next", "has_more" => true})

          conn.request_path == continue ->
            assert body == %{"cursor" => "next"}
            Req.Test.json(conn, %{key => [%{"n" => 2}], "has_more" => false})
        end
      end)
    end

    test "FileRequests.stream/1" do
      two_pages("/2/file_requests/list_v2", "/2/file_requests/list/continue", "file_requests")

      assert @client |> Magpie.FileRequests.stream() |> Enum.to_list() == [
               %{"n" => 1},
               %{"n" => 2}
             ]
    end

    test "Sharing.list_folders_stream/1" do
      two_pages("/2/sharing/list_folders", "/2/sharing/list_folders/continue", "entries")

      assert @client |> Magpie.Sharing.list_folders_stream() |> Enum.to_list() ==
               [%{"n" => 1}, %{"n" => 2}]
    end

    test "Files.search_stream/2" do
      two_pages("/2/files/search_v2", "/2/files/search/continue_v2", "matches")

      assert @client |> Files.search_stream("report") |> Enum.to_list() == [
               %{"n" => 1},
               %{"n" => 2}
             ]
    end
  end

  describe "struct helpers pass a Dropbox error through" do
    setup do
      Req.Test.stub(Magpie, &fail(&1, 409, "path/not_found/.."))
      :ok
    end

    test "Users.current_account_to_struct/1" do
      assert {:error, %Error{status: 409}} = Magpie.Users.current_account_to_struct(@client)
    end

    test "Users.get_space_usage_to_struct/1" do
      assert {:error, %Error{status: 409}} = Magpie.Users.get_space_usage_to_struct(@client)
    end

    test "Sharing.create_shared_link_to_struct/2" do
      assert {:error, %Error{status: 409}} =
               Magpie.Sharing.create_shared_link_to_struct(@client, "/missing")
    end
  end

  describe "LiveView.UploadWriter" do
    test "returns the error when the commit is refused" do
      Req.Test.stub(Magpie, fn conn ->
        case conn.request_path do
          "/2/files/upload_session/start" -> Req.Test.json(conn, %{"session_id" => "s1"})
          "/2/files/upload_session/finish" -> fail(conn, 409, "path/conflict/file/..")
        end
      end)

      assert {:ok, state} = Magpie.LiveView.UploadWriter.init(client: @client, path: "/a.pdf")
      assert {:ok, state} = Magpie.LiveView.UploadWriter.write_chunk("abc", state)
      assert {:error, %Error{} = error} = Magpie.LiveView.UploadWriter.close(state, :done)
      assert Error.conflict?(error)
    end
  end

  describe "downloads" do
    @tag :tmp_dir
    test "a download that stops halfway closes the file it was writing to", %{tmp_dir: dir} do
      partial = Path.join(dir, "partial")
      metadata = %{direction: :download, path: "/a"}
      sink = Magpie.Progress.wrap(File.stream!(partial), nil, nil, metadata)

      chunks =
        Stream.map(["first", :lost], fn
          :lost -> raise "connection lost"
          chunk -> chunk
        end)

      assert_raise RuntimeError, "connection lost", fn -> Enum.into(chunks, sink) end
      assert File.read!(partial) == "first"
    end

    @tag :tmp_dir
    test "the low-level request works without transfer options", %{tmp_dir: dir} do
      destination = Path.join(dir, "a.txt")
      Req.Test.stub(Magpie, &Plug.Conn.send_resp(&1, 200, "content"))

      assert {:ok, %{path: ^destination}} =
               Magpie.download_file_request(
                 @client,
                 Magpie.upload_url(),
                 "files/download",
                 [],
                 %{"Dropbox-API-Arg" => ~s({"path":"/a.txt"})},
                 destination
               )

      assert File.read!(destination) == "content"
    end

    @tag :tmp_dir
    test "a destination that cannot be replaced is an error, with no leftovers", %{tmp_dir: dir} do
      destination = Path.join(dir, "taken")
      File.mkdir_p!(Path.join(destination, "inside"))
      Req.Test.stub(Magpie, &Plug.Conn.send_resp(&1, 200, "content"))

      assert {:error, reason} = Files.download_file(@client, "/a.txt", destination)
      assert is_atom(reason)
      assert File.ls!(dir) == ["taken"]
    end
  end

  describe "requests" do
    test "an explicit base URL is used as given" do
      Req.Test.stub(Magpie, fn conn ->
        assert conn.host == "custom.example"
        assert conn.request_path == "/api/ping"
        Req.Test.json(conn, %{"ok" => true})
      end)

      assert {:ok, %{"ok" => true}} =
               Magpie.post_url(@client, "https://custom.example/api", "/ping")
    end

    test "a span reports results that are not HTTP responses" do
      assert Magpie.Telemetry.span(%{endpoint: "/local"}, fn -> :done end) == :done
    end
  end

  describe "retries of read requests" do
    test "wait the delay the client's function returns" do
      test_pid = self()

      client =
        Client.new("fake-token",
          retry: [delay: &delay_for(test_pid, &1)]
        )

      sequence(%{
        "/2/files/get_metadata" => [
          {500, %{"error_summary" => "internal/.."}},
          %{".tag" => "file", "name" => "a"}
        ]
      })

      assert {:ok, %FileMetadata{name: "a"}} = Storage.stat(client, "/a")
      assert_received {:delay_for, 0}
    end

    test "cover lost connections" do
      sequence(%{"/2/files/get_metadata" => [:timeout, %{".tag" => "file", "name" => "a"}]})

      assert {:ok, %FileMetadata{name: "a"}} = Storage.stat(@client, "/a")
      assert requests("/2/files/get_metadata") == 2
    end

    test "are skipped when the backoff would outlast the time budget" do
      client = Client.new("fake-token", retry: [])
      sequence(%{"/2/files/get_metadata" => [{500, %{"error_summary" => "internal/.."}}]})

      assert {:error, %Error{status: 500}} = Storage.stat(client, "/a", request: [timeout: 200])
      assert requests("/2/files/get_metadata") == 1
    end

    test "cover unprocessed HTTP/2 requests and nothing unknown" do
      request = Req.new()

      assert {:delay, delay} =
               Magpie.Telemetry.retry(request, %Req.HTTPError{
                 protocol: :http2,
                 reason: :unprocessed
               })

      assert delay in 900..1000
      refute Magpie.Telemetry.retry(request, %RuntimeError{message: "bug"})
    end
  end

  describe "Magpie.Retry" do
    defp unavailable, do: {:error, %Error{status: 503}}

    test "backs off exponentially, with up to 10% of jitter" do
      assert Retry.backoff(0) in 900..1000
      assert Retry.backoff(3) in 7200..8000
    end

    test "does not wait past the client's deadline" do
      client = %{
        Client.new("fake-token", retry: [])
        | deadline: System.monotonic_time(:millisecond) + 50
      }

      test_pid = self()

      assert unavailable() ==
               Retry.run(client, "/x", :idempotent, fn retries ->
                 send(test_pid, {:attempt, retries})
                 unavailable()
               end)

      assert_received {:attempt, 0}
      refute_received {:attempt, 1}
    end

    test "honours the delay Dropbox asked for" do
      client = Client.new("fake-token", retry: [])

      assert {:ok, 1} =
               Retry.run(client, "/x", :rejected, fn
                 0 -> {:error, %Error{status: 429, retry_after: 0}}
                 retries -> {:ok, retries}
               end)
    end

    test "uses the delay function, and rejects a delay that is not a duration" do
      test_pid = self()

      client =
        Client.new("fake-token",
          retry: [delay: &delay_for(test_pid, &1)]
        )

      assert {:ok, 1} =
               Retry.run(client, "/x", :idempotent, fn
                 0 -> unavailable()
                 retries -> {:ok, retries}
               end)

      assert_received {:delay_for, 0}

      client = Client.new("fake-token", retry: [delay: fn _count -> :soon end])

      assert_raise ArgumentError, "invalid retry delay", fn ->
        Retry.run(client, "/x", :idempotent, fn _ -> unavailable() end)
      end
    end

    test "repeats an unprocessed HTTP/2 request, but not an unknown failure" do
      assert {:ok, 1} =
               Retry.run(@client, "/x", :idempotent, fn
                 0 -> raise Req.HTTPError, protocol: :http2, reason: :unprocessed
                 retries -> {:ok, retries}
               end)

      assert_raise Req.TransportError, fn ->
        Retry.run(@client, "/x", :idempotent, fn _ ->
          raise Req.TransportError, reason: :nxdomain
        end)
      end
    end

    test "never repeats a commit that failed for any other reason" do
      test_pid = self()

      assert unavailable() ==
               Retry.run(@client, "/x", :rejected, fn retries ->
                 send(test_pid, {:attempt, retries})
                 unavailable()
               end)

      refute_received {:attempt, 1}
    end
  end

  describe "upload sessions" do
    test "accept a stream of bytes" do
      test_pid = self()

      Req.Test.stub(Magpie, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:sent, conn.request_path, body})

        case conn.request_path do
          "/2/files/upload_session/start" -> Req.Test.json(conn, %{"session_id" => "s1"})
          "/2/files/upload_session/append_v2" -> Req.Test.json(conn, nil)
          "/2/files/upload_session/finish" -> Req.Test.json(conn, %{"name" => "a.txt"})
        end
      end)

      assert {:ok, %FileMetadata{}} =
               Files.upload_stream(@client, "/a.txt", ~c"abc", chunk_size: 2)

      assert_received {:sent, "/2/files/upload_session/append_v2", "ab"}
      assert_received {:sent, "/2/files/upload_session/finish", "c"}
    end

    test "return the error of a repeated commit that fails for another reason" do
      sequence(%{
        "/2/files/upload_session/start" => [%{"session_id" => "s1"}],
        "/2/files/upload_session/append_v2" => [nil],
        "/2/files/upload_session/finish" => [
          {429, %{"error_summary" => "too_many_write_operations/.."}},
          {409, %{"error_summary" => "path/conflict/file/.."}}
        ]
      })

      assert {:error, %Error{} = error} =
               Files.upload_stream(@client, "/a.txt", ["abc"], chunk_size: 2)

      assert Error.conflict?(error)
      assert requests("/2/files/upload_session/finish") == 2
    end

    test "a checkpoint that is already loaded stays as it is" do
      checkpoint = %UploadCheckpoint{session_id: "s", offset: 0, path: "/a", size: 1, mtime: 1}
      assert UploadCheckpoint.load(checkpoint) == checkpoint
    end
  end

  describe "Storage.put_many/3 with commit: :batch and an answer it cannot use" do
    defp commit_answer(answer) do
      Req.Test.stub(Magpie, fn conn ->
        case conn.request_path do
          "/2/files/upload_session/start" ->
            Req.Test.json(conn, %{"session_id" => "s1"})

          "/2/files/upload_session/finish_batch_v2" ->
            case answer do
              {status, json} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
              json -> Req.Test.json(conn, json)
            end
        end
      end)
    end

    defp put_two,
      do:
        Storage.put_many(@client, [{"/a", {:binary, "a"}}, {"/b", {:binary, "b"}}],
          commit: :batch
        )

    test "reports a Dropbox error on every entry" do
      commit_answer({400, %{"error_summary" => "bad_request/.."}})

      assert {:ok, [{"/a", {:error, %Error{status: 400}}}, {"/b", {:error, %Error{status: 400}}}]} =
               put_two()
    end

    test "reports a result list of the wrong length on every entry" do
      commit_answer(%{"entries" => [%{".tag" => "success", "name" => "a"}]})

      assert {:ok, [{"/a", {:error, %Error{status: 200} = error}}, {"/b", {:error, %Error{}}}]} =
               put_two()

      assert error.endpoint == "/files/upload_session/finish_batch_v2"
    end

    test "reports an answer without results on every entry" do
      commit_answer(%{"async_job_id" => "job"})

      assert {:ok, [{"/a", {:error, %Error{status: 200, body: %{"async_job_id" => "job"}}}}, _]} =
               put_two()
    end

    test "reports an entry it does not recognise on that entry alone" do
      commit_answer(%{
        "entries" => [
          %{".tag" => "pending"},
          %{".tag" => "failure", "failure" => "unreadable"}
        ]
      })

      assert {:ok,
              [
                {"/a", {:error, %Error{status: 200, body: %{".tag" => "pending"}}}},
                {"/b", {:error, %Error{status: 409, summary: "other/.."}}}
              ]} = put_two()
    end

    @tag :tmp_dir
    test "sends a small local file whole and verifies it", %{tmp_dir: dir} do
      local = Path.join(dir, "small.txt")
      File.write!(local, "small")
      test_pid = self()

      Req.Test.stub(Magpie, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case conn.request_path do
          "/2/files/upload_session/start" ->
            send(test_pid, {:started, arg(conn), body})
            Req.Test.json(conn, %{"session_id" => "s1"})

          "/2/files/upload_session/finish_batch_v2" ->
            Req.Test.json(conn, %{
              "entries" => [
                %{
                  ".tag" => "success",
                  "name" => "small.txt",
                  "content_hash" => Magpie.Metadata.content_hash("small")
                }
              ]
            })
        end
      end)

      assert {:ok, [{"/small.txt", {:ok, %FileMetadata{name: "small.txt"}}}]} =
               Storage.put_many(@client, [{"/small.txt", {:file, local}}],
                 commit: :batch,
                 verify: true
               )

      assert_received {:started, %{"close" => true}, "small"}
    end
  end

  describe "Magpie.Error" do
    test "predicates answer false for anything that is not that error" do
      other = %RuntimeError{message: "other"}

      refute Error.integrity?(other)
      refute Error.conflict?(other)
      refute Error.upload_traffic_limit?(other)
      refute Error.rate_limited?(other)
      refute Error.auth?(other)
      assert Error.required_scope(other) == nil
    end

    test "auth?/1 covers rejected and forbidden requests" do
      assert Error.auth?(Error.new(401, %{"error_summary" => "invalid_access_token/.."}))
      assert Error.auth?(Error.new(403, "forbidden"))
    end

    test "tags are found in atom-keyed and list-shaped bodies" do
      assert Error.conflict?(%Error{status: 409, body: %{error: %{tag: "conflict"}}})
      assert Error.conflict?(%Error{status: 409, body: %{"error" => [%{".tag" => "conflict"}]}})
    end

    test "an upload session error that says nothing about the session has no offset" do
      error = Error.new(409, %{"error" => %{".tag" => "path", "path" => %{".tag" => "conflict"}}})
      assert Error.correct_offset(error) == nil
      assert Error.upload_session_error(error) == nil
    end

    test "headers are read whatever shape they arrive in" do
      assert Error.new(500, "x", [{:server, "nginx"}, {"X-Dropbox-Request-Id", "abc"}]).request_id ==
               "abc"

      assert Error.new(500, "x", nil).request_id == nil
      assert Error.new(429, %{}, %{"retry-after" => [5]}).retry_after == nil
    end

    test "the message shows the body when Dropbox sent no summary" do
      assert Exception.message(Error.new(500, "boom")) == ~s(Dropbox returned status 500: "boom")
    end

    test "CursorError tells the application to rebuild its state" do
      assert Exception.message(%Magpie.CursorError{}) =~ "state rebuild required"
    end
  end

  describe "options" do
    test "a client accepts unknown scopes and its own endpoint URLs" do
      client = Client.new("fake-token", scopes: nil, base_url: "https://proxy.example/2")
      assert Client.option(client, :base_url) == "https://proxy.example/2"

      for invalid <- ["ftp://proxy.example", "proxy.example", 42] do
        assert_raise ArgumentError, ~r/:upload_url/, fn ->
          Client.new("fake-token", upload_url: invalid)
        end
      end
    end

    test "write modes can be given as Dropbox tags" do
      test_pid = self()

      Req.Test.stub(Magpie, fn conn ->
        send(test_pid, {:mode, arg(conn)["mode"]})
        Req.Test.json(conn, %{"name" => "a"})
      end)

      update = %{".tag" => "update", "update" => "rev1"}
      assert {:ok, _} = Storage.put(@client, "/a", {:binary, "a"}, mode: update)
      assert_received {:mode, ^update}

      assert {:ok, _} = Storage.put(@client, "/a", {:binary, "a"}, mode: %{".tag" => "overwrite"})
      assert_received {:mode, %{".tag" => "overwrite"}}

      for invalid <- [%{".tag" => "update", "update" => ""}, %{".tag" => "replace"}, :add] do
        assert_raise ArgumentError, ~r/:mode/, fn ->
          Storage.put(@client, "/a", {:binary, "a"}, mode: invalid)
        end
      end
    end
  end

  describe "token server" do
    test "status reports keep everything but the sensitive entries" do
      status = %{state: %{refresh_token: "secret"}, message: {:set, "secret"}, pid: self()}

      assert Magpie.Auth.TokenServer.format_status(status) ==
               %{state: :redacted, message: :redacted, pid: self()}
    end

    @tag :capture_log
    test "a client whose token server cannot start says so" do
      Process.flag(:trap_exit, true)

      assert_raise RuntimeError, "could not start Magpie.Auth.TokenServer", fn ->
        Client.new(
          refresh_token: "refresh",
          app_key: "key",
          app_secret: "secret",
          name: {:via, BrokenRegistry, :dropbox_token}
        )
      end
    end
  end

  describe "Webhook.Plug" do
    test "answers 400 when the request body cannot be read" do
      conn = Plug.Test.conn(:post, "/webhook", "ignored")
      {_adapter, state} = conn.adapter
      conn = %{conn | adapter: {UnreadableBody, state}}

      opts =
        Magpie.Webhook.Plug.init(
          path: "/webhook",
          app_secret: "secret",
          notify: fn _accounts -> flunk("must not notify") end
        )

      conn = Magpie.Webhook.Plug.call(conn, opts)
      assert conn.status == 400
      assert conn.halted
    end
  end
end
