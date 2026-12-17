defmodule ExNVR.Nerves.BackupTest do
  @moduledoc false
  use ExNVR.DataCase, async: false

  import Mimic

  alias ExNVR.{Disk, RemoteConnection}
  alias ExNVR.Nerves.{Backup, DiskMounter, SystemSettings}
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @fstab """
  UUID="1234-abcd" /data/media ext4 defaults 0 1
  UUID="missing" /data/other ext4 defaults 0 1
  """

  # Bypass crashes on ranch 2.x, which the firmware uses
  defmodule S3Server do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(opts[:pid], {:upload, conn.method, Map.new(conn.req_headers), body})
      Plug.Conn.send_resp(conn, opts[:status], "")
    end
  end

  setup :set_mimic_global
  setup :verify_on_exit!

  setup_all do
    Mimic.copy(Disk)
    Mimic.copy(DiskMounter)
    Mimic.copy(RemoteConnection)
    :ok
  end

  setup %{tmp_dir: tmp_dir} do
    start_supervised!({SystemSettings, [path: Path.join(tmp_dir, "settings.json")]})

    {:ok, _settings} =
      SystemSettings.update(%{
        kit_serial: "KIT-1",
        router: %{username: "admin", password: "pass"}
      })

    part = %Disk.Part{fs: %Disk.FS{uuid: "1234-abcd", mountpoint: "/data/media"}}
    stub(Disk, :list_drives, fn -> {:ok, [%Disk{serial: "SN1", parts: [part]}]} end)
    stub(DiskMounter, :list_fstab_entries, fn -> @fstab end)

    database = Path.join(tmp_dir, "source.db")
    {:ok, conn} = Sqlite3.open(database)

    :ok =
      Sqlite3.execute(conn, """
      PRAGMA journal_mode=WAL;
      CREATE TABLE schema_migrations (version INTEGER);
      INSERT INTO schema_migrations VALUES (20250101000000), (20260314000000);
      CREATE TABLE items (id INTEGER PRIMARY KEY, data BLOB);
      INSERT INTO items (data) VALUES (randomblob(500000));
      """)

    on_exit(fn -> Sqlite3.close(conn) end)

    work_base = Path.join(tmp_dir, "it's a disk")
    File.mkdir_p!(work_base)

    %{conn: conn, work_base: work_base, opts: [database: database, base_dirs: [work_base]]}
  end

  describe "create_archive/2" do
    test "contains the database, the settings and the disks", ctx do
      files = archive_files(ctx)

      assert files |> Map.keys() |> Enum.sort() == ["ex_nvr.db", "metadata.json", "settings.json"]

      assert %{"kit_serial" => "KIT-1", "router" => %{"password" => "pass"}} =
               JSON.decode!(files["settings.json"])

      assert %{
               "format_version" => 1,
               "kit_serial" => "KIT-1",
               "schema_version" => 20_260_314_000_000,
               "disks" => [
                 %{
                   "uuid" => "1234-abcd",
                   "mountpoint" => "/data/media",
                   "fstype" => "ext4",
                   "serial" => "SN1"
                 },
                 %{"uuid" => "missing", "serial" => nil}
               ]
             } = JSON.decode!(files["metadata.json"])
    end

    test "takes a consistent snapshot while the database is written", ctx do
      %{conn: conn, tmp_dir: tmp_dir} = ctx

      writer =
        Task.async(fn ->
          Stream.repeatedly(fn ->
            :ok = Sqlite3.execute(conn, "INSERT INTO items (data) VALUES (randomblob(1000))")
          end)
          |> Enum.take_while(fn _ok ->
            receive do
              :stop -> false
            after
              0 -> true
            end
          end)
          |> length()
        end)

      files = archive_files(ctx)
      send(writer.pid, :stop)
      assert Task.await(writer) > 0

      restored = Path.join(tmp_dir, "restored.db")
      File.write!(restored, files["ex_nvr.db"])
      {:ok, restored_conn} = Sqlite3.open(restored)
      assert query(restored_conn, "PRAGMA integrity_check") == ["ok"]
      assert [count] = query(restored_conn, "SELECT COUNT(*) FROM items")
      assert count >= 1
      Sqlite3.close(restored_conn)
    end
  end

  describe "run/1" do
    test "uploads the archive and deletes it", %{opts: opts, work_base: work_base} do
      url = start_server(200)
      test_pid = self()

      expect(RemoteConnection, :push_and_wait, fn "backup-upload-url", payload, _timeout ->
        [dir] = File.ls!(work_base)
        send(test_pid, {:mode, File.stat!(Path.join(work_base, dir)).mode})
        send(test_pid, {:payload, payload})
        {:ok, %{"url" => url, "headers" => %{"x-amz-test" => "1"}}}
      end)

      assert {:ok, %{size: size, sha256: sha256} = result} = Backup.run(opts)

      assert_received {:payload, ^result}
      assert_received {:mode, mode}
      assert Bitwise.band(mode, 0o777) == 0o700

      assert_received {:upload, "PUT", headers, body}
      assert byte_size(body) == size
      assert Base.encode16(:crypto.hash(:sha256, body), case: :lower) == sha256
      assert headers["content-length"] == to_string(size)
      assert headers["x-amz-test"] == "1"
      refute Map.has_key?(headers, "transfer-encoding")

      assert File.ls!(work_base) == []
    end

    test "deletes the archive when the upload fails", %{opts: opts, work_base: work_base} do
      url = start_server(403)
      expect(RemoteConnection, :push_and_wait, fn _, _, _ -> {:ok, %{"url" => url}} end)

      assert {:error, {:upload, 403}} = Backup.run(opts)
      assert File.ls!(work_base) == []
    end

    test "fails when there is no upload url", %{opts: opts, work_base: work_base} do
      expect(RemoteConnection, :push_and_wait, fn _, _, _ -> {:error, :timeout} end)
      assert {:error, {:upload_url, :timeout}} = Backup.run(opts)

      expect(RemoteConnection, :push_and_wait, fn _, _, _ -> {:ok, %{}} end)
      assert {:error, {:upload_url, :invalid_reply}} = Backup.run(opts)

      expect(RemoteConnection, :push_and_wait, fn _, _, _ -> exit(:noproc) end)
      assert {:error, {:upload_url, :not_connected}} = Backup.run(opts)

      assert File.ls!(work_base) == []
    end

    test "uses the next disk when the first is not usable", ctx do
      not_a_dir = Path.join(ctx.tmp_dir, "file")
      File.write!(not_a_dir, "")
      opts = Keyword.put(ctx.opts, :base_dirs, [not_a_dir, ctx.work_base])
      expect(RemoteConnection, :push_and_wait, fn _, _, _ -> {:error, :timeout} end)

      assert {:error, {:upload_url, :timeout}} = Backup.run(opts)
      assert {:error, :no_usable_disk} = Backup.run(Keyword.put(opts, :base_dirs, [not_a_dir]))
    end
  end

  test "parse_fstab/1 ignores invalid lines" do
    assert [%{uuid: "a", mountpoint: "/data/media", fstype: "ext4"}] =
             Backup.parse_fstab(
               "\n# comment\nUUID=\"a\" /data/media ext4 defaults 0 1\n\nUUID=b\n"
             )
  end

  defp archive_files(%{work_base: dir, opts: opts}) do
    assert {:ok, archive} = Backup.create_archive(dir, opts)
    {:ok, files} = :erl_tar.extract(to_charlist(archive), [:memory, :compressed])
    Map.new(files, fn {name, data} -> {to_string(name), data} end)
  end

  defp query(conn, sql) do
    {:ok, statement} = Sqlite3.prepare(conn, sql)
    {:row, row} = Sqlite3.step(conn, statement)
    Sqlite3.release(conn, statement)
    row
  end

  defp start_server(status) do
    start_supervised!(
      {Plug.Cowboy,
       scheme: :http,
       plug: {S3Server, pid: self(), status: status},
       options: [port: 0, ref: __MODULE__.Server]}
    )

    "http://localhost:#{:ranch.get_port(__MODULE__.Server)}/kit/backup.tar.gz?signature=secret"
  end
end
