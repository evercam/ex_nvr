defmodule ExNVR.Devices.OnvifTest do
  use ExUnit.Case, async: true

  import Mimic

  alias ExNVR.Devices.Cameras.{
    DateTimeSettings,
    Firmware,
    ImageSettings,
    NetworkSettings,
    RecordingSettings,
    Timezones
  }

  alias ExNVR.Devices.Cameras.HttpClient.Milesight
  alias ExNVR.Devices.Onvif
  alias ExNVR.Devices.Onvif.AutoConfig
  alias ExOnvif.Devices.NetworkInterface
  alias ExOnvif.PTZ
  alias ExOnvif.Schemas.{FloatRange, Space1DDescription}

  @device %ExOnvif.Device{manufacturer: "HIKVISION"}

  setup_all do
    Mimic.copy(ExOnvif.Devices)
    Mimic.copy(ExOnvif.Media2)
    Mimic.copy(ExOnvif.PTZ)
    Mimic.copy(Milesight)
    Mimic.copy(Firmware)
  end

  setup do
    stub(ExOnvif.Media2, :get_profiles, fn _device -> {:error, :unavailable} end)
    stub(Milesight, :sd_card_status, fn _url, _opts -> {:ok, :ready} end)
    stub(Milesight, :set_recording_settings, fn _url, _settings, _opts -> :ok end)
    stub(ExOnvif.Devices, :get_network_interfaces, fn _device -> {:error, :unavailable} end)
    :ok
  end

  describe "auto_configure/2 date & time" do
    test "set NTP server and timezone before anything else" do
      test_pid = self()

      stub(ExOnvif.Media2, :get_profiles, fn _device ->
        send(test_pid, :profiles)
        {:error, :unavailable}
      end)

      expect(ExOnvif.Devices, :set_ntp, fn _device, ntp ->
        assert %{from_dhcp: false, ntp_manual: %{type: :dns, dns_name: "time1.google.com"}} = ntp
        send(test_pid, :ntp)
        :ok
      end)

      expect(ExOnvif.Devices, :set_system_date_and_time, fn _device, date_time ->
        assert %{date_time_type: :ntp, daylight_savings: true} = date_time
        assert date_time.time_zone.tz == "GMT0IST,M3.5.0/1,M10.5.0"
        :ok
      end)

      assert %AutoConfig{date_time: :ok, main_stream: {:error, :unavailable}} =
               Onvif.auto_configure(@device, timezone: "Europe/Dublin")

      assert {:messages, [:ntp, :profiles]} = Process.info(self(), :messages)
    end

    test "skipped when no timezone is provided" do
      reject(ExOnvif.Devices, :set_ntp, 2)
      assert %AutoConfig{date_time: nil} = Onvif.auto_configure(@device)
    end

    test "unknown timezone" do
      reject(ExOnvif.Devices, :set_ntp, 2)

      assert %AutoConfig{date_time: {:error, {:unknown_timezone, "Mars/Olympus"}}} =
               Onvif.auto_configure(@device, timezone: "Mars/Olympus")
    end

    test "camera error" do
      expect(ExOnvif.Devices, :set_ntp, fn _device, _ntp -> {:error, :timeout} end)
      reject(ExOnvif.Devices, :set_system_date_and_time, 2)

      assert %AutoConfig{date_time: {:error, :timeout}} =
               Onvif.auto_configure(@device, timezone: "Europe/Dublin")
    end
  end

  describe "auto_configure/2 Milesight OSD" do
    setup do
      stub(Milesight, :set_date_time, fn _url, _settings, _opts -> :ok end)
      stub(Milesight, :set_image_settings, fn _url, _settings, _opts -> :ok end)

      %{device: %ExOnvif.Device{manufacturer: "Milesight Technology Co.,Ltd."}}
    end

    for {timezone, date_format} <- [
          {"America/Chicago", :mdy},
          {"US/Pacific", :mdy},
          {"Pacific/Honolulu", :mdy},
          {"America/Toronto", :dmy},
          {"Europe/Dublin", :dmy},
          {nil, :dmy}
        ] do
      test "use #{date_format} date format for #{inspect(timezone)} timezone", %{device: device} do
        expect(Milesight, :set_osd, fn _url, osd, _opts ->
          assert osd.date_format == unquote(date_format)
          :ok
        end)

        assert %{osd: :ok} = Onvif.auto_configure(device, timezone: unquote(timezone))
      end
    end
  end

  test "auto_configure/2 uses Milesight API to configure date & time" do
    device = %ExOnvif.Device{manufacturer: "Milesight Technology Co.,Ltd."}

    reject(ExOnvif.Devices, :set_ntp, 2)
    stub(Milesight, :set_image_settings, fn _url, _settings, _opts -> :ok end)
    stub(Milesight, :set_osd, fn _url, _osd, _opts -> :ok end)

    expect(Milesight, :set_date_time, fn _url, settings, _opts ->
      assert %DateTimeSettings{timezone: "US/Central", ntp_server: "time1.google.com"} = settings
      :ok
    end)

    assert %AutoConfig{date_time: :ok} = Onvif.auto_configure(device, timezone: "US/Central")
  end

  describe "auto_configure/2 Milesight SD card" do
    setup do
      stub(Milesight, :set_date_time, fn _url, _settings, _opts -> :ok end)
      stub(Milesight, :set_image_settings, fn _url, _settings, _opts -> :ok end)
      stub(Milesight, :set_osd, fn _url, _osd, _opts -> :ok end)

      %{device: %ExOnvif.Device{manufacturer: "Milesight Technology Co.,Ltd."}}
    end

    test "format unformatted card and record 24/7", %{device: device} do
      expect(Milesight, :sd_card_status, fn _url, _opts -> {:ok, :unformatted} end)
      expect(Milesight, :format_sd_card, fn _url, _opts -> :ok end)

      expect(Milesight, :set_recording_settings, fn _url, settings, _opts ->
        assert %RecordingSettings{stream: :main, schedule: :always, overwrite: true} = settings
        :ok
      end)

      assert %AutoConfig{sd_card: :ok, sd_recording: :ok} = Onvif.auto_configure(device)
    end

    test "do not format a formatted card", %{device: device} do
      reject(Milesight, :format_sd_card, 2)
      assert %AutoConfig{sd_card: :ok, sd_recording: :ok} = Onvif.auto_configure(device)
    end

    test "no SD card", %{device: device} do
      expect(Milesight, :sd_card_status, fn _url, _opts -> {:ok, :not_inserted} end)
      reject(Milesight, :format_sd_card, 2)
      reject(Milesight, :set_recording_settings, 3)

      assert %AutoConfig{sd_card: {:error, :no_sd_card}, sd_recording: nil} =
               Onvif.auto_configure(device)
    end

    test "bad SD card", %{device: device} do
      expect(Milesight, :sd_card_status, fn _url, _opts -> {:ok, :bad} end)
      reject(Milesight, :set_recording_settings, 3)

      assert %AutoConfig{sd_card: {:error, {:sd_card, :bad}}, sd_recording: nil} =
               Onvif.auto_configure(device)
    end

    test "format error", %{device: device} do
      expect(Milesight, :sd_card_status, fn _url, _opts -> {:ok, :unformatted} end)
      expect(Milesight, :format_sd_card, fn _url, _opts -> {:error, {500, "boom"}} end)
      reject(Milesight, :set_recording_settings, 3)

      assert %AutoConfig{sd_card: {:error, {500, "boom"}}, sd_recording: nil} =
               Onvif.auto_configure(device)
    end
  end

  describe "auto_configure/2 steps" do
    setup do
      %{device: %ExOnvif.Device{manufacturer: "Milesight Technology Co.,Ltd."}}
    end

    test "supported steps", %{device: device} do
      assert Onvif.auto_config_steps(device) == [
               :date_time,
               :streams,
               :image_settings,
               :osd,
               :sd_card,
               :network
             ]

      assert Onvif.auto_config_steps(@device) == [:date_time, :streams, :network]

      assert Onvif.auto_config_steps(%ExOnvif.Device{manufacturer: "AXIS"}) == [
               :date_time,
               :streams,
               :network
             ]
    end

    test "run only the selected steps", %{device: device} do
      reject(Milesight, :set_date_time, 3)
      reject(ExOnvif.Media2, :get_profiles, 1)
      reject(Milesight, :set_image_settings, 3)
      reject(Milesight, :sd_card_status, 2)
      reject(Milesight, :set_recording_settings, 3)
      expect(Milesight, :set_osd, fn _url, _osd, _opts -> :ok end)

      assert Onvif.auto_configure(device, timezone: "Europe/Dublin", steps: [:osd]) ==
               %AutoConfig{osd: :ok}
    end

    test "skip SD card recording", %{device: device} do
      stub(Milesight, :set_date_time, fn _url, _settings, _opts -> :ok end)
      stub(Milesight, :set_image_settings, fn _url, _settings, _opts -> :ok end)
      stub(Milesight, :set_osd, fn _url, _osd, _opts -> :ok end)
      reject(Milesight, :sd_card_status, 2)
      reject(Milesight, :set_recording_settings, 3)

      assert %AutoConfig{date_time: :ok, osd: :ok, sd_card: nil, sd_recording: nil} =
               Onvif.auto_configure(device,
                 timezone: "Europe/Dublin",
                 steps: [:date_time, :streams, :image_settings, :osd]
               )
    end

    test "enable lens distortion correction with image settings", %{device: device} do
      expect(Milesight, :set_image_settings, fn _url, settings, _opts ->
        assert %ImageSettings{
                 brightness: 50,
                 contrast: 65,
                 saturation: 60,
                 ldc: true
               } = settings

        :ok
      end)

      assert %AutoConfig{image_settings: :ok} =
               Onvif.auto_configure(device, steps: [:image_settings])
    end

    test "zoom out with image settings after a firmware upgrade", %{device: device} do
      device = %{device | ptz_ver20_service_path: "/onvif/ptz"}
      stub(Milesight, :set_image_settings, fn _url, _settings, _opts -> :ok end)
      expect_zoom_node(zoom_space())

      expect(PTZ, :absolute_move, fn ^device, move ->
        assert %PTZ.AbsoluteMove{profile_token: "profile_1", position: position} = move
        assert %PTZ.Vector{zoom: 0.0, zoom_space: "zoom-space", pan_tilt: nil} = position
        {:error, %{status: 500, response: "busy"}}
      end)

      assert %AutoConfig{image_settings: {:error, %{status: 500}}} =
               Onvif.auto_configure(device, steps: [:image_settings], zoom_out: true)

      reject(PTZ, :absolute_move, 2)

      assert %AutoConfig{image_settings: :ok} =
               Onvif.auto_configure(device, steps: [:image_settings])
    end

    test "skip streams on other vendors" do
      reject(ExOnvif.Media2, :get_profiles, 1)
      assert Onvif.auto_configure(@device, steps: []) == %AutoConfig{}
    end
  end

  describe "zoom_out/1" do
    setup do
      %{device: %ExOnvif.Device{ptz_ver20_service_path: "/onvif/ptz"}}
    end

    test "move to the widest zoom, pan and tilt untouched", %{device: device} do
      expect_zoom_node(zoom_space())

      expect(PTZ, :absolute_move, fn ^device, move ->
        assert move.position == %PTZ.Vector{zoom: 0.0, zoom_space: "zoom-space"}
        :ok
      end)

      assert :ok = Onvif.zoom_out(device)
    end

    test "skip cameras without zoom", %{device: device} do
      reject(PTZ, :absolute_move, 2)
      assert :ok = Onvif.zoom_out(%{device | ptz_ver20_service_path: nil})

      expect_zoom_node(nil)
      assert :ok = Onvif.zoom_out(device)

      expect(ExOnvif.Media2, :get_profiles, fn _device ->
        {:ok, [%{reference_token: "profile_1"}]}
      end)

      expect(PTZ, :get_configurations, fn _device, "profile_1" ->
        {:error, %{status: 500, response: "no ptz"}}
      end)

      assert :ok = Onvif.zoom_out(device)
    end
  end

  defp zoom_space do
    %Space1DDescription{uri: "zoom-space", x_range: %FloatRange{min: 0.0, max: 1.0}}
  end

  defp expect_zoom_node(zoom_space) do
    expect(ExOnvif.Media2, :get_profiles, fn _device ->
      {:ok, [%{reference_token: "profile_1"}, %{reference_token: "profile_2"}]}
    end)

    expect(PTZ, :get_configurations, fn _device, "profile_1" ->
      {:ok, %PTZ.Configurations{node_token: "node_1"}}
    end)

    expect(PTZ, :get_node, fn _device, "node_1" ->
      {:ok,
       %PTZ.Node{
         supported_ptz_spaces: %PTZ.Node.SupportedPTZSpaces{
           absolute_zoom_position_space: zoom_space
         }
       }}
    end)
  end

  describe "firmware" do
    @firmware %Firmware{version: "52.8.0.5", url: "https://fw/52", sha256: "abc"}
    @info %{platform: "52", version: "52.8.0.4", model: "SP111"}

    setup do
      stub(Firmware, :available?, fn -> true end)
      stub(Milesight, :firmware_info, fn _url, _opts -> {:ok, @info} end)

      device = %ExOnvif.Device{
        manufacturer: "Milesight Technology Co.,Ltd.",
        address: "http://camera",
        serial_number: "6CF17E000001"
      }

      %{device: device}
    end

    test "is only offered with a remote connection", %{device: device} do
      assert :firmware in Onvif.auto_config_steps(device)
      refute :firmware in Onvif.auto_config_steps(@device)

      stub(Firmware, :available?, fn -> false end)
      refute :firmware in Onvif.auto_config_steps(device)
    end

    test "upgrade when the assigned firmware differs", %{device: device} do
      expect(Firmware, :assigned, fn request ->
        assert request == %{
                 vendor: "Milesight Technology Co.,Ltd.",
                 model: "SP111",
                 platform: "52",
                 version: "52.8.0.4",
                 serial: "6CF17E000001"
               }

        {:ok, @firmware}
      end)

      assert %AutoConfig{firmware: {:upgrade, "52.8.0.4", @firmware}} =
               Onvif.auto_configure(device, steps: [:firmware])
    end

    test "up to date", %{device: device} do
      stub(Firmware, :assigned, fn _request -> {:ok, %{@firmware | version: "52.8.0.4"}} end)
      assert %AutoConfig{firmware: :ok} = Onvif.auto_configure(device, steps: [:firmware])

      stub(Firmware, :assigned, fn _request -> {:ok, nil} end)
      assert %AutoConfig{firmware: :ok} = Onvif.auto_configure(device, steps: [:firmware])
    end

    test "check errors", %{device: device} do
      stub(Firmware, :assigned, fn _request -> {:error, :timeout} end)

      assert %AutoConfig{firmware: {:error, :timeout}} =
               Onvif.auto_configure(device, steps: [:firmware])
    end

    test "upgrade_firmware/4 uploads and waits for the new version", %{device: device} do
      expect(Firmware, :download, fn @firmware -> {:ok, "/tmp/fw"} end)

      expect(Milesight, :upgrade_firmware, fn "http://camera", "/tmp/fw", opts ->
        assert opts[:filename] == "52"
        {:error, %Req.TransportError{reason: :closed}}
      end)

      Milesight
      |> expect(:firmware_info, fn _url, _opts -> {:error, :econnrefused} end)
      |> expect(:firmware_info, fn _url, _opts -> {:ok, %{@info | version: "52.8.0.5"}} end)

      test_pid = self()
      notify = &send(test_pid, {:progress, &1})

      assert :ok = Onvif.upgrade_firmware(device, @firmware, notify, poll_interval: 0)

      assert_received {:progress, :downloading}
      assert_received {:progress, :uploading}
      assert_received {:progress, :rebooting}
      assert_received {:progress, :ok}
    end

    test "upgrade_firmware/4 times out", %{device: device} do
      stub(Firmware, :download, fn _firmware -> {:ok, "/tmp/fw"} end)
      stub(Milesight, :upgrade_firmware, fn _url, _path, _opts -> :ok end)

      assert {:error, {:upgrade_timeout, "52.8.0.5"}} =
               Onvif.upgrade_firmware(device, @firmware, fn _ -> :ok end,
                 poll_interval: 1,
                 timeout: 10
               )
    end

    test "upgrade_firmware/4 stops on download errors", %{device: device} do
      stub(Firmware, :download, fn _firmware -> {:error, :checksum_mismatch} end)
      reject(Milesight, :upgrade_firmware, 3)

      test_pid = self()
      notify = &send(test_pid, {:progress, &1})

      assert {:error, :checksum_mismatch} = Onvif.upgrade_firmware(device, @firmware, notify)
      assert_received {:progress, {:error, :checksum_mismatch}}
      refute_received {:progress, :uploading}
    end
  end

  describe "assign_static_ip/3" do
    @camera %ExOnvif.Device{
      address: "http://192.168.5.190",
      username: "admin",
      password: "pass",
      manufacturer: "HIKVISION"
    }
    setup do
      stub(ExOnvif.Devices, :get_network_interfaces, fn _device -> {:ok, [interface(true)]} end)
      stub(ExOnvif.Devices, :set_network_default_gateway, fn _device, _gateway -> :ok end)
      stub(ExOnvif.Devices, :set_dns, fn _device, _dns -> :ok end)
      :ok
    end

    test "moves the camera to the first free address" do
      expect(ExOnvif.Devices, :set_network_interfaces, fn @camera, "eth0", config ->
        assert %{ipv4: %{enabled: true, dhcp: false, manual: [manual]}} = config
        assert %{address: "192.168.8.103", prefix_length: 24} = manual
        {:ok, true}
      end)

      expect(ExOnvif.Devices, :system_reboot, fn @camera -> {:ok, %{message: "rebooting"}} end)

      new_device = %{@camera | address: "http://192.168.8.103"}

      ExOnvif.Device
      |> expect(:new, fn "http://192.168.8.103", "admin", "pass" -> {:error, :econnrefused} end)
      |> expect(:new, fn "http://192.168.8.103", "admin", "pass" -> {:ok, new_device} end)

      expect(ExOnvif.Devices, :set_network_default_gateway, fn ^new_device, ["192.168.8.1"] ->
        :ok
      end)

      expect(ExOnvif.Devices, :set_dns, fn ^new_device, ["192.168.8.1"] -> :ok end)

      assert {:ok, %{from: "192.168.5.190", to: "192.168.8.103", device: ^new_device}} =
               Onvif.assign_static_ip(@camera, %NetworkSettings{}, opts())
    end

    test "the connection dropped by the switch counts as applied" do
      expect(ExOnvif.Devices, :set_network_interfaces, fn _device, _token, _config ->
        {:error, %{status: nil, response: :closed}}
      end)

      reject(ExOnvif.Devices, :system_reboot, 1)

      expect(ExOnvif.Device, :new, fn url, _user, _password ->
        {:ok, %{@camera | address: url}}
      end)

      assert {:ok, %{to: "192.168.8.103"}} =
               Onvif.assign_static_ip(@camera, %NetworkSettings{}, opts())
    end

    test "keeps the address of a camera already static in the network" do
      camera = %{@camera | address: "http://192.168.8.110"}

      stub(ExOnvif.Devices, :get_network_interfaces, fn _device ->
        {:ok, [interface(false, "192.168.8.110")]}
      end)

      reject(ExOnvif.Devices, :set_network_interfaces, 3)
      expect(ExOnvif.Devices, :set_dns, fn ^camera, ["192.168.8.1"] -> :ok end)

      assert {:ok, %{from: "192.168.8.110", to: "192.168.8.110", device: ^camera}} =
               Onvif.assign_static_ip(camera, %NetworkSettings{}, opts())
    end

    test "camera unreachable on its new address" do
      stub(ExOnvif.Devices, :set_network_interfaces, fn _device, _token, _config ->
        {:ok, false}
      end)

      stub(ExOnvif.Device, :new, fn _url, _user, _password -> {:error, :timeout} end)
      reject(ExOnvif.Devices, :set_network_default_gateway, 2)

      assert {:error, {:unreachable, "192.168.8.103"}} =
               Onvif.assign_static_ip(@camera, %NetworkSettings{}, opts())
    end

    test "camera rejects the address" do
      fault = %ExOnvif.Fault{code: %{value: "env:Sender"}, reason: "Invalid address"}

      expect(ExOnvif.Devices, :set_network_interfaces, fn _device, _token, _config ->
        {:error, fault}
      end)

      reject(ExOnvif.Device, :new, 3)

      assert {:error, ^fault} = Onvif.assign_static_ip(@camera, %NetworkSettings{}, opts())
    end

    test "no free address" do
      settings = %NetworkSettings{subnet: "192.168.8.0/30", first_host: 1}

      assert {:error, :no_free_address} =
               Onvif.assign_static_ip(@camera, settings,
                 used_addresses: ["192.168.8.1", "192.168.8.2"]
               )
    end

    test "runs last in auto_configure/2" do
      expect(ExOnvif.Devices, :set_network_interfaces, fn _device, _token, _config ->
        send(self(), :network)
        {:ok, false}
      end)

      expect(ExOnvif.Media2, :get_profiles, fn _device ->
        send(self(), :profiles)
        {:error, :unavailable}
      end)

      stub(ExOnvif.Device, :new, fn url, _user, _password -> {:ok, %{@camera | address: url}} end)

      assert %AutoConfig{network: {:ok, %{to: "192.168.8.103"}}} =
               Onvif.auto_configure(@camera, [steps: [:network, :streams]] ++ opts())

      assert {:messages, [:profiles, :network]} = Process.info(self(), :messages)
    end

    defp opts,
      do: [poll_interval: 0, timeout: 50, used_addresses: ["192.168.8.101", "192.168.8.102"]]

    defp interface(dhcp, address \\ "192.168.5.190") do
      %NetworkInterface{
        token: "eth0",
        enabled: true,
        ipv4: %NetworkInterface.IPv4{
          enabled: true,
          config: %NetworkInterface.IPv4.Config{
            dhcp: dhcp,
            manual: %NetworkInterface.PrefixedIPAddress{address: address, prefix_length: 24}
          }
        }
      }
    end
  end

  test "NetworkSettings" do
    settings = %NetworkSettings{subnet: "10.0.0.0/30", first_host: 1}
    assert Enum.to_list(NetworkSettings.hosts(settings)) == ["10.0.0.1", "10.0.0.2"]
    assert NetworkSettings.prefix_length(%NetworkSettings{}) == 24
    assert NetworkSettings.in_subnet?("192.168.8.0/24", "192.168.8.254")
    refute NetworkSettings.in_subnet?("192.168.8.0/24", "192.168.5.1")
    refute NetworkSettings.in_subnet?("not a subnet", "192.168.8.1")
  end

  test "timezones" do
    assert {:ok, "EST5EDT,M3.2.0,M11.1.0"} = Timezones.posix("America/New_York")
    assert {:ok, "IST-5:30"} = Timezones.posix("Asia/Kolkata")
    assert {:ok, "UTC0"} = Timezones.posix("UTC")
    assert :error = Timezones.posix("Mars/Olympus")

    assert Timezones.country("America/New_York") == "US"
    # aliases resolve to the canonical zone country
    assert Timezones.country("US/Pacific") == "US"
    assert Timezones.country("Europe/Zagreb") == "HR"
    assert Timezones.country("UTC") == nil
    assert Timezones.country("Mars/Olympus") == nil
    assert Timezones.country(nil) == nil
  end

  describe "probe_vendor/1" do
    test "guesses the vendor from the name and model scopes" do
      assert Onvif.probe_vendor(probe(["onvif://www.onvif.org/hardware/MS-C8166-FIPE"])) ==
               :milesight

      assert Onvif.probe_vendor(probe(["onvif://www.onvif.org/name/Evercam%20Camera"])) ==
               :milesight

      assert Onvif.probe_vendor(probe(["onvif://www.onvif.org/hardware/DS-2CD2143G2-I"])) == :hik
      assert Onvif.probe_vendor(probe(["onvif://www.onvif.org/name/HIKVISION"])) == :hik
      assert Onvif.probe_vendor(probe(["onvif://www.onvif.org/name/AXIS"])) == :axis

      assert Onvif.probe_vendor(
               probe([
                 "onvif://www.onvif.org/hardware/HW1",
                 "onvif://www.onvif.org/location/ms-office"
               ])
             ) ==
               :unknown

      assert Onvif.probe_vendor(probe([])) == :unknown
    end

    defp probe(scopes), do: %ExOnvif.Discovery.Probe{scopes: scopes}
  end
end
