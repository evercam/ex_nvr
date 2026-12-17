defmodule ExNVR.Nerves.Backup.Scheduler do
  @moduledoc """
  Run a backup of the kit every `backup_interval_days` days, as set in the system settings.

  The date of the last backup is stored on disk, so reboots neither skip nor repeat a backup.
  """

  use GenServer

  require Logger

  alias ExNVR.Nerves.{Backup, SystemSettings, SystemStatus}

  @default_path "/data/backup.json"
  @tick to_timeout(minute: 5)
  # random, so that the kits don't upload at the same time after a fleet update
  @min_initial_delay to_timeout(minute: 5)
  @max_initial_delay to_timeout(minute: 35)
  @min_backoff to_timeout(minute: 15)
  @max_backoff to_timeout(hour: 6)
  @run_timeout to_timeout(hour: 2)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  @spec due?(DateTime.t() | nil, DateTime.t(), pos_integer()) :: boolean()
  def due?(nil, _now, _interval_days), do: true

  def due?(last_backup_at, now, interval_days) do
    elapsed = DateTime.diff(now, last_backup_at)
    # a date in the future comes from a wrong clock
    elapsed < 0 or elapsed >= interval_days * 24 * 60 * 60
  end

  @doc false
  @spec backoff(pos_integer()) :: pos_integer()
  def backoff(failures), do: min(@min_backoff * 2 ** min(failures - 1, 10), @max_backoff)

  @impl true
  def init(opts) do
    config = Application.get_env(:ex_nvr_fw, Backup, [])

    if Keyword.get(opts, :enabled, config[:enabled] || false) do
      path = Keyword.get(opts, :path, @default_path)

      state = %{
        path: path,
        tick: Keyword.get(opts, :tick, @tick),
        min_backoff: opts[:min_backoff],
        run_timeout: Keyword.get(opts, :run_timeout, @run_timeout),
        status: read_status(path),
        failures: 0,
        task: nil,
        timer: nil
      }

      initial_delay = Keyword.get_lazy(opts, :initial_delay, &initial_delay/0)
      {:ok, schedule(state, initial_delay), {:continue, :clean}}
    else
      :ignore
    end
  end

  @impl true
  def handle_continue(:clean, state) do
    clean()
    SystemStatus.set(:backup, state.status)
    {:noreply, state}
  end

  @impl true
  def handle_info(:check, state) do
    settings = SystemSettings.get_settings()

    if ready?(settings) and
         due?(state.status.last_backup_at, DateTime.utc_now(), settings.backup_interval_days) do
      {:noreply, start_backup(state)}
    else
      {:noreply, schedule(state, state.tick)}
    end
  end

  @impl true
  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, result)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    clean()
    {:noreply, finish(state, {:error, {:crashed, reason}})}
  end

  @impl true
  def handle_info({:backup_timeout, ref}, %{task: %Task{ref: ref} = task} = state) do
    case Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        {:noreply, finish(state, result)}

      _other ->
        clean()
        {:noreply, finish(state, {:error, :timeout})}
    end
  end

  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  # in its own process, listing the disks may be slow or fail
  defp clean, do: Task.Supervisor.start_child(ExNVR.TaskSupervisor, &Backup.clean/0)

  defp ready?(settings) do
    settings.configured and settings.kit_serial != nil and NervesTime.synchronized?()
  end

  defp start_backup(state) do
    Logger.info("[Backup] Starting backup")
    task = Task.Supervisor.async_nolink(ExNVR.TaskSupervisor, fn -> Backup.run() end)
    timer = Process.send_after(self(), {:backup_timeout, task.ref}, state.run_timeout)
    %{state | task: task, timer: timer}
  end

  defp finish(state, {:ok, %{size: size}}) do
    Logger.info("[Backup] Backup completed, #{size} bytes uploaded")
    status = %{last_backup_at: DateTime.utc_now(), size: size, error: nil}

    with {:error, reason} <- File.write(state.path, JSON.encode!(Map.delete(status, :error))) do
      Logger.error("[Backup] Could not save the backup date: #{inspect(reason)}")
    end

    schedule(update_status(%{state | failures: 0}, status), state.tick)
  end

  defp finish(state, {:error, reason}) do
    failures = state.failures + 1
    delay = state.min_backoff || backoff(failures)
    error = inspect(reason)
    Logger.error("[Backup] Backup failed, retrying in #{div(delay, 1000)}s: #{error}")

    %{state | failures: failures}
    |> update_status(%{state.status | error: error})
    |> schedule(delay)
  end

  defp update_status(state, status) do
    SystemStatus.set(:backup, status)
    %{state | status: status}
  end

  defp schedule(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | task: nil, timer: Process.send_after(self(), :check, delay)}
  end

  defp initial_delay, do: Enum.random(@min_initial_delay..@max_initial_delay)

  defp read_status(path) do
    with {:ok, data} <- File.read(path),
         {:ok, %{"last_backup_at" => date, "size" => size}} when is_binary(date) <-
           JSON.decode(data),
         {:ok, last_backup_at, _offset} <- DateTime.from_iso8601(date) do
      %{last_backup_at: last_backup_at, size: size, error: nil}
    else
      _error -> %{last_backup_at: nil, size: nil, error: nil}
    end
  end
end
