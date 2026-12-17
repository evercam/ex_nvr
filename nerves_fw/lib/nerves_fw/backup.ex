defmodule ExNVR.Nerves.Backup do
  @moduledoc """
  Archive what is needed to rebuild the kit and upload it using a presigned url.

  The archive contains secrets (cameras and router credentials), it must not be kept on disk.
  """

  require Logger

  alias ExNVR.{Disk, RemoteConnection, Repo}
  alias ExNVR.Nerves.{DiskMounter, SystemSettings, Utils}
  alias Exqlite.Sqlite3

  @format_version 1
  @data_dir "/data/ex_nvr"
  @work_dir ".backup"
  @chunk_size 64 * 1024
  @busy_timeout to_timeout(second: 10)
  @request_timeout to_timeout(second: 20)
  @upload_response_timeout to_timeout(minute: 2)
  # free space left for the system when working on the disk holding the database
  @headroom_bytes 256 * 1024 * 1024

  @type result :: %{size: non_neg_integer(), sha256: String.t()}

  @spec run(Keyword.t()) :: {:ok, result()} | {:error, term()}
  def run(opts \\ []) do
    clean(opts)

    try do
      with {:ok, dir} <- create_work_dir(opts),
           {:ok, archive} <- create_archive(dir, opts),
           result = %{size: File.stat!(archive).size, sha256: sha256(archive)},
           {:ok, url, headers} <- request_upload_url(result),
           :ok <- upload(archive, result.size, url, headers) do
        {:ok, result}
      end
    after
      clean(opts)
    end
  end

  @doc """
  Delete files left by an interrupted backup.
  """
  @spec clean(Keyword.t()) :: :ok
  def clean(opts \\ []) do
    opts |> base_dirs() |> Enum.each(&File.rm_rf(Path.join(&1, @work_dir)))
  end

  @spec create_archive(Path.t(), Keyword.t()) :: {:ok, Path.t()} | {:error, term()}
  def create_archive(dir, opts \\ []) do
    snapshot = Path.join(dir, "ex_nvr.db")
    archive = Path.join(dir, "backup.tar.gz")
    settings = SystemSettings.get_settings()

    with {:ok, schema_version} <- snapshot_database(database(opts), snapshot),
         :ok <- write_archive(archive, snapshot, settings, metadata(settings, schema_version)) do
      File.rm(snapshot)
      {:ok, archive}
    end
  end

  @doc false
  @spec parse_fstab(String.t()) :: [map()]
  def parse_fstab(fstab) do
    fstab
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line) do
        ["UUID=" <> uuid, mountpoint, fstype | _rest] ->
          [%{uuid: String.trim(uuid, "\""), mountpoint: mountpoint, fstype: fstype}]

        _other ->
          []
      end
    end)
  end

  defp create_work_dir(opts) do
    needed = 2 * database_size(database(opts)) + @headroom_bytes

    opts
    |> base_dirs()
    |> Stream.filter(&(Utils.available_bytes(&1) >= needed))
    |> Enum.find_value({:error, :no_usable_disk}, &make_work_dir/1)
  end

  # a failing hard drive may be mounted read-only, try the next one
  defp make_work_dir(base_dir) do
    dir = Path.join(base_dir, @work_dir)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700) do
      {:ok, dir}
    else
      {:error, reason} ->
        Logger.warning("[Backup] Cannot use #{base_dir}: #{inspect(reason)}")
        nil
    end
  end

  # hard drives first to spare the SD card
  defp base_dirs(opts), do: opts[:base_dirs] || mounted_disks() ++ [@data_dir]

  defp mounted_disks do
    for %{mountpoint: mountpoint, mounted: true} <- disks(), do: mountpoint
  end

  defp database(opts), do: opts[:database] || Keyword.fetch!(Repo.config(), :database)

  defp database_size(database) do
    [database, database <> "-wal"]
    |> Enum.map(fn path ->
      case File.stat(path) do
        {:ok, stat} -> stat.size
        _error -> 0
      end
    end)
    |> Enum.sum()
  end

  # on its own connection, to not hold one from the pool while the database is copied
  defp snapshot_database(database, dest) do
    with {:ok, conn} <- Sqlite3.open(database, mode: :readonly) do
      try do
        with :ok <- Sqlite3.set_busy_timeout(conn, @busy_timeout),
             :ok <- Sqlite3.execute(conn, "VACUUM INTO '#{String.replace(dest, "'", "''")}'") do
          schema_version(conn)
        end
      after
        Sqlite3.close(conn)
      end
    end
  end

  defp schema_version(conn) do
    with {:ok, statement} <- Sqlite3.prepare(conn, "SELECT MAX(version) FROM schema_migrations") do
      result = Sqlite3.step(conn, statement)
      Sqlite3.release(conn, statement)

      case result do
        {:row, [version]} -> {:ok, version}
        other -> {:error, {:schema_version, other}}
      end
    end
  end

  defp metadata(settings, schema_version) do
    %{
      format_version: @format_version,
      kit_serial: settings.kit_serial,
      app_version: to_string(Application.spec(:ex_nvr_fw, :vsn)),
      schema_version: schema_version,
      created_at: DateTime.utc_now(),
      disks: Enum.map(disks(), &Map.delete(&1, :mounted))
    }
  end

  # from fstab, to include disks that are expected but not connected
  defp disks do
    drives =
      case Disk.list_drives() do
        {:ok, drives} -> drives
        _error -> []
      end

    for entry <- parse_fstab(DiskMounter.list_fstab_entries()) do
      drive = Enum.find(drives, &has_uuid?(&1, entry.uuid))

      Map.merge(entry, %{
        serial: drive && drive.serial,
        mounted: drive != nil and Disk.has_mountpoint?(drive, entry.mountpoint)
      })
    end
  end

  defp has_uuid?(drive, uuid),
    do: Enum.any?([drive | drive.parts], &(&1.fs && &1.fs.uuid == uuid))

  defp write_archive(archive, snapshot, settings, metadata) do
    with {:ok, tar} <- :erl_tar.open(to_charlist(archive), [:write, :compressed]) do
      # without chunks, the whole database is loaded into memory
      result =
        with :ok <- :erl_tar.add(tar, to_charlist(snapshot), ~c"ex_nvr.db", chunks: @chunk_size),
             :ok <- :erl_tar.add(tar, JSON.encode!(settings), ~c"settings.json", []) do
          :erl_tar.add(tar, JSON.encode!(metadata), ~c"metadata.json", [])
        end

      with :ok <- :erl_tar.close(tar), do: result
    end
  end

  defp sha256(path) do
    path
    |> File.stream!(@chunk_size)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp request_upload_url(payload) do
    case RemoteConnection.push_and_wait("backup-upload-url", payload, @request_timeout) do
      {:ok, %{"url" => url} = reply} when is_binary(url) -> {:ok, url, reply["headers"] || %{}}
      {:error, reason} -> {:error, {:upload_url, reason}}
      _other -> {:error, {:upload_url, :invalid_reply}}
    end
  catch
    :exit, _reason -> {:error, {:upload_url, :not_connected}}
  end

  # never log the url, it gives write access to the bucket
  defp upload(archive, size, url, headers) do
    Logger.info("[Backup] Uploading archive of #{size} bytes")

    # S3 rejects chunked encoding, the size must be set explicitly
    req =
      [
        url: url,
        headers: headers,
        body: File.stream!(archive, @chunk_size),
        retry: false,
        redirect: false,
        receive_timeout: @upload_response_timeout
      ]
      |> Req.new()
      |> Req.Request.put_header("content-length", to_string(size))

    case Req.put(req) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> {:error, {:upload, status}}
      {:error, error} -> {:error, {:upload, Exception.message(error)}}
    end
  end
end
