defmodule ExNVR.Nerves.Backup.SchedulerTest do
  @moduledoc false
  use ExNVR.DataCase, async: false

  import Mimic

  alias ExNVR.Nerves.{Backup, SystemSettings, SystemStatus}
  alias ExNVR.Nerves.Backup.Scheduler

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup :set_mimic_global
  setup :verify_on_exit!

  setup_all do
    Mimic.copy(Backup)
    Mimic.copy(NervesTime)
    Mimic.copy(SystemStatus)
    :ok
  end

  setup %{tmp_dir: tmp_dir} do
    start_supervised!({SystemSettings, [path: Path.join(tmp_dir, "settings.json")]})
    {:ok, _settings} = SystemSettings.update(%{kit_serial: "KIT-1", configured: true})

    test_pid = self()
    stub(Backup, :clean, fn -> :ok end)
    stub(NervesTime, :synchronized?, fn -> true end)

    stub(SystemStatus, :set, fn :backup, status ->
      send(test_pid, {:status, status})
      :ok
    end)

    stub(Backup, :run, fn ->
      send(test_pid, :backup)
      {:ok, %{size: 10, sha256: "abc"}}
    end)

    path = Path.join(tmp_dir, "backup.json")
    %{path: path, opts: [enabled: true, path: path, initial_delay: 0, tick: 10, min_backoff: 10]}
  end

  test "due?/3" do
    now = ~U(2026-12-16 10:00:00Z)

    assert Scheduler.due?(nil, now, 2)
    assert Scheduler.due?(DateTime.add(now, -48, :hour), now, 2)
    assert Scheduler.due?(DateTime.add(now, -24, :hour), now, 1)
    assert Scheduler.due?(DateTime.add(now, 1, :hour), now, 2)
    refute Scheduler.due?(DateTime.add(now, -47, :hour), now, 2)
  end

  test "backoff/1 is capped" do
    assert Scheduler.backoff(1) == to_timeout(minute: 15)
    assert Scheduler.backoff(2) == to_timeout(minute: 30)
    assert Scheduler.backoff(1000) == to_timeout(hour: 6)
  end

  test "is disabled by default", %{path: path} do
    assert :ignore = Scheduler.start_link(path: path)
  end

  test "runs once per interval, also after a restart", %{opts: opts} do
    start_supervised!({Scheduler, opts})

    assert_receive :backup, 1000
    assert_receive {:status, %{last_backup_at: %DateTime{}, size: 10, error: nil}}, 1000
    refute_receive :backup, 100

    stop_supervised!(Scheduler)
    start_supervised!({Scheduler, opts})

    assert_receive {:status, %{last_backup_at: %DateTime{}, size: 10}}, 1000
    refute_receive :backup, 100
  end

  test "uses the interval from the system settings", %{opts: opts, path: path} do
    two_days_ago = DateTime.add(DateTime.utc_now(), -47, :hour)
    File.write!(path, JSON.encode!(%{last_backup_at: two_days_ago, size: 10}))

    start_supervised!({Scheduler, opts})
    refute_receive :backup, 100

    {:ok, _settings} = SystemSettings.update(%{backup_interval_days: 1})
    assert_receive :backup, 1000
  end

  test "retries after an error or a crash", %{opts: opts} do
    expect(Backup, :run, fn -> {:error, :no_usable_disk} end)
    expect(Backup, :run, fn -> raise "boom" end)

    start_supervised!({Scheduler, opts})

    assert_receive {:status, %{last_backup_at: nil, error: ":no_usable_disk"}}, 1000
    assert_receive {:status, %{last_backup_at: nil, error: "{:crashed" <> _rest}}, 1000
    assert_receive {:status, %{size: 10, error: nil}}, 1000
  end

  test "stops a backup that takes too long", %{opts: opts} do
    expect(Backup, :run, fn -> Process.sleep(:infinity) end)
    start_supervised!({Scheduler, Keyword.put(opts, :run_timeout, 50)})

    assert_receive {:status, %{error: ":timeout"}}, 1000
    assert_receive :backup, 1000
  end

  test "waits for the kit to be configured and the clock to be synchronized", %{opts: opts} do
    {:ok, _settings} = SystemSettings.update(%{configured: false})
    start_supervised!({Scheduler, opts})
    refute_receive :backup, 100

    stub(NervesTime, :synchronized?, fn -> false end)
    {:ok, _settings} = SystemSettings.update(%{configured: true})
    refute_receive :backup, 100

    stub(NervesTime, :synchronized?, fn -> true end)
    assert_receive :backup, 1000
  end
end
