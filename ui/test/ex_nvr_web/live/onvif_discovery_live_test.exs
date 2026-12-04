defmodule ExNVRWeb.OnvifDiscoveryLiveTest do
  @moduledoc false

  use ExNVRWeb.ConnCase

  import ExNVR.AccountsFixtures
  import ExNVR.DevicesFixtures
  import Mimic
  import Phoenix.LiveViewTest

  alias ExNVR.Devices.Cameras.HttpClient.Milesight
  alias ExNVR.Devices.Cameras.NetworkSettings
  alias ExNVR.Devices.Onvif.AutoConfig
  alias ExOnvif.Devices.{NetworkInterface, SystemDateAndTime}
  alias ExOnvif.Discovery.Probe
  alias ExOnvif.Media.VideoResolution
  alias ExOnvif.Media2.{Profile, VideoEncoderConfigurationOption}

  @probes [
    %Probe{
      types: ["dn:NetworkVideoTransmitter", "tds:Device"],
      scopes: [
        "onvif://www.onvif.org/Profile/Streaming",
        "onvif://www.onvif.org/name/Camera 1",
        "onvif://www.onvif.org/hardware/HW1"
      ],
      request_guid: "uuid:00000000-0000-0000-0000-000000000000",
      address: ["http://192.168.1.100/onvif/device_service"],
      device_ip: "192.168.1.100"
    },
    %Probe{
      types: ["dn:NetworkVideoTransmitter", "tds:Device"],
      scopes: [
        "onvif://www.onvif.org/Profile/Streaming",
        "onvif://www.onvif.org/name/Camera 2",
        "onvif://www.onvif.org/hardware/HW2"
      ],
      request_guid: "uuid:00000000-0000-0000-0000-000000000001",
      address: ["http://192.168.1.200/onvif/device_service"],
      device_ip: "192.168.1.200"
    }
  ]

  setup_all do
    Mimic.copy(ExOnvif.Devices)
    Mimic.copy(ExOnvif.Media2)
    Mimic.copy(ExNVR.Devices.Onvif)
    Mimic.copy(Milesight)
  end

  setup %{conn: conn} do
    stub(ExOnvif.Devices, :get_network_protocols, fn _device -> {:ok, []} end)
    {:ok, conn: log_in_user(conn, user_fixture())}
  end

  test "render onvif discovery page", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/onvif-discovery")

    assert html =~ "Device Discovery"
    assert html =~ "Found 0 Device"
    assert html =~ "Network Settings"

    assert lv
           |> form("#discover_settings_form")
           |> has_element?()

    assert lv
           |> element("button", "Scan Network")
           |> has_element?()
  end

  test "Render found devices", %{conn: conn} do
    expect(ExOnvif.Discovery, :probe, fn _params -> @probes end)

    {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")

    html =
      lv
      |> element("button", "Scan Network")
      |> render_click()

    assert html =~ "Found 2 Device(s)"

    assert html =~ "Camera 1"
    assert html =~ "192.168.1.100"
    assert lv |> element("#192\\.168\\.1\\.100 button") |> has_element?()

    assert html =~ "Camera 2"
    assert html =~ "192.168.1.200"
    assert lv |> element("#192\\.168\\.1\\.200 button") |> has_element?()
  end

  test "wrong credentials accepted by device information", %{conn: conn} do
    expect(ExOnvif.Discovery, :probe, fn _params -> @probes end)

    expect(ExOnvif.Device, :init, fn probe, "admin", "wrong" ->
      {:ok,
       %ExOnvif.Device{address: List.first(probe.address), username: "admin", password: "wrong"}}
    end)

    expect(ExOnvif.Devices, :get_network_protocols, fn _device ->
      {:error,
       %ExOnvif.Fault{
         code: %ExOnvif.Fault.Code{
           value: "SOAP-ENV:Sender",
           subcode: %ExOnvif.Fault.SubCode{value: "ter:NotAuthorized"}
         },
         reason: "Sender not authorized"
       }}
    end)

    {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
    lv |> element("button", "Scan Network") |> render_click()

    expect(Milesight, :activation_status, fn "http://192.168.1.200", _opts -> {:ok, :active} end)
    lv |> element("#192\\.168\\.1\\.200 button", "Authenticate") |> render_click()
    assert_push_event(lv, "js-exec", %{to: "#camera-authentication", attr: "data-show"})

    _html =
      lv
      |> element("#auth-form")
      |> render_submit(%{username: "admin", password: "wrong", id: "192.168.1.200"})

    assert lv |> element("#auth-form", "Invalid credentials") |> has_element?()
    assert lv |> element("#192\\.168\\.1\\.200 button", "Authenticate") |> has_element?()
  end

  test "activate device", %{conn: conn} do
    expect(ExOnvif.Discovery, :probe, fn _params -> @probes end)
    stub(ExOnvif.Devices, :get_network_interfaces, fn _device -> {:error, :unavailable} end)
    stub(ExOnvif.Media2, :get_profiles, fn _device -> {:ok, []} end)

    {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
    lv |> element("button", "Scan Network") |> render_click()

    expect(Milesight, :activation_status, fn "http://192.168.1.200", _opts -> {:ok, :inactive} end)

    lv |> element("#192\\.168\\.1\\.200 button", "Authenticate") |> render_click()
    assert_push_event(lv, "js-exec", %{to: "#camera-activation", attr: "data-show"})

    activation_form = element(lv, "#activation-form")

    _html =
      render_submit(activation_form, %{
        password: "Password12",
        password_confirmation: "Password34",
        id: "192.168.1.200"
      })

    assert lv |> element("#activation-form", "Passwords do not match") |> has_element?()

    _html =
      render_submit(activation_form, %{
        password: "short",
        password_confirmation: "short",
        id: "192.168.1.200"
      })

    assert lv
           |> element("#activation-form", "Password must be 8 to 64 characters")
           |> has_element?()

    expect(Milesight, :activate, fn "http://192.168.1.200", "Password12", _opts -> :ok end)

    expect(ExOnvif.Device, :init, fn probe, "admin", "Password12" ->
      {:ok,
       %ExOnvif.Device{
         address: List.first(probe.address),
         username: "admin",
         password: "Password12",
         media_ver20_service_path: "/onvif/Media2"
       }}
    end)

    render_submit(activation_form, %{
      password: "Password12",
      password_confirmation: "Password12",
      id: "192.168.1.200"
    })

    assert lv |> element("#192\\.168\\.1\\.200 button", "View Details") |> has_element?()
  end

  describe "Render details" do
    setup do
      expect(ExOnvif.Discovery, :probe, fn _params -> @probes end)

      expect(ExOnvif.Device, :init, fn probe, "admin", "pass" ->
        {:ok,
         %ExOnvif.Device{
           manufacturer: "Evercam",
           model: "B11",
           serial_number: "B11-DZ10",
           address: List.first(probe.address),
           scopes: probe.scopes,
           username: "admin",
           password: "pass",
           media_ver10_service_path: "/onvif/Media",
           media_ver20_service_path: "/onvif/Media2",
           system_date_time: %SystemDateAndTime{
             date_time_type: "Manual",
             daylight_savings: "true",
             time_zone: %SystemDateAndTime.TimeZone{tz: "CST-01:00"}
           }
         }}
      end)

      expect(ExOnvif.Devices, :get_network_interfaces, fn _device ->
        {:ok,
         [
           %NetworkInterface{
             info: %NetworkInterface.Info{name: "eth0", hw_address: "aa:bb:cc:00:11:22"},
             ipv4: %NetworkInterface.IPv4{
               enabled: true,
               config: %NetworkInterface.IPv4.Config{
                 dhcp: false,
                 manual: %{address: "192.168.1.200", prefix_length: 24}
               }
             }
           }
         ]}
      end)

      expect(ExOnvif.Media2, :get_profiles, fn _device ->
        {:ok,
         [
           %Profile{
             reference_token: "Profile_1",
             name: "mainStream",
             video_encoder_configuration: %Profile.VideoEncoder{
               encoding: :h265,
               resolution: %VideoResolution{width: 3840, height: 2160},
               rate_control: %Profile.VideoEncoder.RateControl{
                 constant_bitrate: true,
                 bitrate_limit: 4096
               }
             }
           },
           %Profile{
             reference_token: "Profile_2",
             name: "subStream",
             video_encoder_configuration: %Profile.VideoEncoder{
               encoding: :h264,
               resolution: %VideoResolution{width: 640, height: 480},
               rate_control: %Profile.VideoEncoder.RateControl{
                 constant_bitrate: false,
                 bitrate_limit: 600
               }
             }
           },
           %Profile{
             reference_token: "Profile_3",
             name: "thirdStream",
             video_encoder_configuration: %Profile.VideoEncoder{
               encoding: :h265,
               resolution: %VideoResolution{width: 1920, height: 1080},
               rate_control: %Profile.VideoEncoder.RateControl{
                 constant_bitrate: false,
                 bitrate_limit: 1536
               }
             }
           }
         ]}
      end)

      expect(ExOnvif.Media2, :get_stream_uri, fn _device, "Profile_1" ->
        {:ok, "rtsp://192.168.1.200:554/main"}
      end)
      |> expect(:get_stream_uri, fn _device, "Profile_2" ->
        {:ok, "rtsp://192.168.1.200:554/sub"}
      end)
      |> expect(:get_stream_uri, fn _device, "Profile_3" ->
        {:ok, "rtsp://192.168.1.200:554/third"}
      end)

      expect(ExOnvif.Media2, :get_snapshot_uri, fn _device, "Profile_1" ->
        {:ok, "http://192.168.1.200:8101/snapshot"}
      end)
      |> expect(:get_snapshot_uri, fn _device, "Profile_2" ->
        {:ok, "http://192.168.1.200:8101/sub"}
      end)
      |> expect(:get_snapshot_uri, fn _device, "Profile_3" ->
        {:ok, "http://192.168.1.200:8101/third"}
      end)

      expect(ExOnvif.Media2, :get_video_encoder_configuration_options, fn _device,
                                                                          profile_token:
                                                                            "Profile_1" ->
        {:ok,
         [
           %VideoEncoderConfigurationOption{
             resolutions_available: [],
             encoding: :h265,
             gov_length_range: [1, 50],
             bitrate_range: %ExOnvif.Schemas.IntRange{min: 10, max: 1000},
             quality_range: %ExOnvif.Schemas.FloatRange{min: 1, max: 10}
           }
         ]}
      end)
      |> expect(:get_video_encoder_configuration_options, fn _device,
                                                             profile_token: "Profile_2" ->
        {:ok,
         [
           %VideoEncoderConfigurationOption{
             resolutions_available: [],
             encoding: :h264,
             gov_length_range: [1, 25],
             bitrate_range: %ExOnvif.Schemas.IntRange{min: 10, max: 100},
             quality_range: %ExOnvif.Schemas.FloatRange{min: 1, max: 10}
           }
         ]}
      end)
      |> expect(:get_video_encoder_configuration_options, fn _device,
                                                             profile_token: "Profile_3" ->
        {:ok,
         [
           %VideoEncoderConfigurationOption{
             resolutions_available: [],
             encoding: :h265,
             gov_length_range: [1, 25],
             bitrate_range: %ExOnvif.Schemas.IntRange{min: 10, max: 500},
             quality_range: %ExOnvif.Schemas.FloatRange{min: 1, max: 10}
           }
         ]}
      end)

      %{discover_params: %{discover_settings: %{username: "admin", password: "pass"}}}
    end

    test "authenticate device", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
      lv |> element("button", "Scan Network") |> render_click()

      auth_form = element(lv, "#auth-form")

      render_submit(auth_form, %{username: "admin", password: "pass", id: "192.168.1.200"})

      assert lv |> element("#192\\.168\\.1\\.100 button", "Authenticate") |> has_element?()
      refute lv |> element("#192\\.168\\.1\\.200 button", "Authenticate") |> has_element?()
      assert lv |> element("#192\\.168\\.1\\.200 button", "View Details") |> has_element?()

      expect(ExOnvif.Device, :init, 1, fn _probe, _user, _pass ->
        {:error, "Invalid Credentials"}
      end)

      render_submit(auth_form, %{username: "admin", password: "pass", id: "192.168.1.200"})
      assert lv |> element("#auth-form", "Invalid credentials") |> has_element?()

      html = render_submit(auth_form, %{username: "admin", password: "pass", id: "192.168.1.2"})
      assert html =~ "could not find device with id"
    end

    test "Show device details", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
      lv |> element("button", "Scan Network") |> render_click()

      lv
      |> element("#auth-form")
      |> render_submit(%{username: "admin", password: "pass", id: "192.168.1.200"})

      html =
        lv
        |> element("#192\\.168\\.1\\.200 button", "View Details")
        |> render_click()

      assert has_element?(lv, "button", "Add to NVR")

      assert html =~ "Hardware Information"
      assert html =~ "Evercam"
      assert html =~ "B11"

      html = lv |> element("div span[phx-click]", "Network") |> render_click()

      assert html =~ "Network Configuration"
      assert html =~ "192.168.1.200"
      assert html =~ "aa:bb:cc:00:11:22"
      assert html =~ "Disabled"

      html = lv |> element("div span[phx-click]", "Date & Time") |> render_click()

      assert html =~ "Time Settings"
      assert html =~ "CST-01:00"

      html = lv |> element("div span[phx-click]", "Streams") |> render_click()

      assert html =~ "mainStream"
      assert html =~ "subStream"
      assert html =~ "thirdStream"
      assert html =~ "3840x2160"
      assert html =~ "640x480"
      assert html =~ "1920x1080"
      assert html =~ "rtsp://192.168.1.200:554/main"
      assert html =~ "rtsp://192.168.1.200:554/sub"
      assert html =~ "rtsp://192.168.1.200:554/third"
      assert html =~ "http://192.168.1.200:8101/snapshot"
      assert html =~ "H.265"
      assert html =~ "H.264"

      assert has_element?(lv, "#stream_selection_form")
    end

    test "Auto configure runs directly when no settings are needed", %{conn: conn} do
      expect(ExNVR.Devices.Onvif, :auto_configure, fn _device, opts ->
        assert opts[:steps] == [:streams]
        %AutoConfig{main_stream: :ok}
      end)

      stub(ExOnvif.Media2, :get_profiles, fn _device -> {:ok, []} end)
      stub(ExOnvif.Devices, :get_system_date_and_time, fn _device -> {:error, :unavailable} end)

      {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
      lv |> element("button", "Scan Network") |> render_click()

      lv
      |> element("#auth-form")
      |> render_submit(%{username: "admin", password: "pass", id: "192.168.1.200"})

      lv
      |> element("#192\\.168\\.1\\.200 button", "View Details")
      |> render_click()

      lv |> form("#auto-config-steps", %{steps: ["", "streams"]}) |> render_change()
      refute has_element?(lv, "#auto-config-form select")

      lv |> element("#auto-config-button") |> render_click()
      assert eventually(fn -> has_element?(lv, "#auto-config-main_stream", "Success") end)
      assert has_element?(lv, "#auto-config-date_time", "Skipped")
    end

    test "Auto configure moves the camera to a static address", %{conn: conn} do
      camera_device_fixture("/tmp", %{url: "http://192.168.8.101"})

      new_device = %ExOnvif.Device{
        manufacturer: "Evercam",
        address: "http://10.0.0.20",
        username: "admin",
        password: "pass",
        media_ver20_service_path: "/onvif/Media2"
      }

      test_pid = self()

      expect(ExNVR.Devices.Onvif, :auto_configure, fn _device, opts ->
        send(test_pid, {:configuring, self()})
        assert_receive :continue, 1_000
        assert opts[:steps] == [:network]

        assert opts[:network] == %NetworkSettings{}
        # NVR devices and discovered cameras are not free
        assert "192.168.8.101" in opts[:used_addresses]
        assert "192.168.1.100" in opts[:used_addresses]
        assert "192.168.1.200" in opts[:used_addresses]

        %AutoConfig{network: {:ok, %{from: "192.168.1.200", to: "10.0.0.20", device: new_device}}}
      end)

      stub(ExOnvif.Media2, :get_profiles, fn _device -> {:ok, []} end)
      stub(ExOnvif.Devices, :get_system_date_and_time, fn _device -> {:error, :unavailable} end)

      {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
      lv |> element("button", "Scan Network") |> render_click()

      lv
      |> element("#auth-form")
      |> render_submit(%{username: "admin", password: "pass", id: "192.168.1.200"})

      lv
      |> element("#192\\.168\\.1\\.200 button", "View Details")
      |> render_click()

      assert has_element?(lv, "#auto-config-steps input[value=network][checked]")
      lv |> form("#auto-config-steps", %{steps: ["", "network"]}) |> render_change()

      # nothing to ask, the addresses are computed
      refute has_element?(lv, "#auto-config-form select")

      # the camera is reached on its new address
      expect(ExOnvif.Devices, :get_network_interfaces, fn ^new_device ->
        {:ok,
         [
           %NetworkInterface{
             info: %NetworkInterface.Info{name: "eth0", hw_address: "aa:bb:cc:00:11:22"},
             ipv4: %NetworkInterface.IPv4{
               enabled: true,
               config: %NetworkInterface.IPv4.Config{
                 dhcp: false,
                 manual: %{address: "10.0.0.20", prefix_length: 24}
               }
             }
           }
         ]}
      end)

      lv |> element("#auto-config-button") |> render_click()

      # runs in background, the page stays responsive
      assert_receive {:configuring, task}
      assert has_element?(lv, "#auto-config-network", "Configuring...")
      send(task, :continue)

      assert eventually(fn -> has_element?(lv, "#auto-config-network", "Success") end)
      assert has_element?(lv, "#auto-config-network", "192.168.1.200 → 10.0.0.20")

      render_click(lv, "close-auto-config-result")
      assert lv |> element("div span[phx-click]", "Network") |> render_click() =~ "10.0.0.20"
    end

    test "Auto configure upgrades the firmware before the other steps", %{conn: conn} do
      firmware = %ExNVR.Devices.Cameras.Firmware{version: "2.0", url: "https://fw", sha256: "abc"}
      test_pid = self()

      stub(ExNVR.Devices.Onvif, :auto_config_steps, fn _device -> [:firmware, :streams] end)

      ExNVR.Devices.Onvif
      |> expect(:auto_configure, fn _device, opts ->
        assert opts[:steps] == [:firmware]
        %AutoConfig{firmware: {:upgrade, "1.0", firmware}}
      end)
      |> expect(:auto_configure, fn _device, opts ->
        assert opts[:steps] == [:streams]
        %AutoConfig{main_stream: :ok}
      end)

      expect(ExNVR.Devices.Onvif, :upgrade_firmware, fn _device, ^firmware, notify ->
        send(test_pid, {:upgrade_started, self(), notify})
        assert_receive :continue, 1_000
        :ok
      end)

      stub(ExOnvif.Media2, :get_profiles, fn _device -> {:ok, []} end)
      stub(ExOnvif.Devices, :get_system_date_and_time, fn _device -> {:error, :unavailable} end)

      {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
      lv |> element("button", "Scan Network") |> render_click()

      lv
      |> element("#auth-form")
      |> render_submit(%{username: "admin", password: "pass", id: "192.168.1.200"})

      lv
      |> element("#192\\.168\\.1\\.200 button", "View Details")
      |> render_click()

      lv |> element("#auto-config-button") |> render_click()

      assert has_element?(lv, "#auto-config-firmware", "Upgrading...")
      assert has_element?(lv, "#auto-config-firmware", "1.0 → 2.0")
      assert has_element?(lv, "#auto-config-main_stream", "Waiting for firmware")

      assert_receive {:upgrade_started, task_pid, notify}
      notify.(:uploading)
      assert has_element?(lv, "#auto-config-firmware", "Uploading...")

      notify.(:ok)
      assert has_element?(lv, "#auto-config-firmware", "Success")

      send(task_pid, :continue)
      assert eventually(fn -> has_element?(lv, "#auto-config-main_stream", "Success") end)
      assert has_element?(lv, "#auto-config-firmware", "Success")
    end

    test "Add to NVR", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/onvif-discovery")
      lv |> element("button", "Scan Network") |> render_click()

      lv
      |> element("#auth-form")
      |> render_submit(%{username: "admin", password: "pass", id: "192.168.1.200"})

      lv
      |> element("#192\\.168\\.1\\.200 button", "View Details")
      |> render_click()

      {:ok, conn} =
        lv
        |> element("button", "Add to NVR")
        |> render_click()
        |> follow_redirect(conn, ~p"/devices/new")

      device_params = Phoenix.Flash.get(conn.assigns.flash, :device_params)
      assert device_params.name == "Camera 2"
      assert device_params.type == :ip
      assert device_params.stream_config.stream_uri == "rtsp://192.168.1.200:554/main"
      assert device_params.stream_config.snapshot_uri == "http://192.168.1.200:8101/snapshot"
      assert device_params.stream_config.sub_stream_uri == "rtsp://192.168.1.200:554/sub"
      assert device_params.stream_config.sub_snapshot_uri == "http://192.168.1.200:8101/sub"
      assert device_params.stream_config.third_stream_uri == "rtsp://192.168.1.200:554/third"
      assert device_params.stream_config.third_snapshot_uri == "http://192.168.1.200:8101/third"
      assert device_params.stream_config.third_profile_token == "Profile_3"
      assert device_params.vendor == "Evercam"
      assert device_params.timezone == "UTC"
    end

    test "Auto configure shows the result of each step", %{conn: conn} do
      expect(ExNVR.Devices.Onvif, :auto_configure, fn _device, opts ->
        assert opts[:timezone] == "Asia/Kolkata"
        assert opts[:steps] == [:date_time]

        %AutoConfig{
          main_stream: :ok,
          sub_stream: {:error, %{status: 500, body: "boom"}},
          date_time: :ok
        }
      end)

      # camera settings are reloaded after auto configuration
      stub(ExOnvif.Media2, :get_profiles, fn _device -> {:ok, []} end)
      stub(ExOnvif.Devices, :get_system_date_and_time, fn _device -> {:error, :unavailable} end)

      {:ok, lv, _html} =
        conn
        |> put_connect_params(%{"timezone" => "Europe/Dublin"})
        |> live(~p"/onvif-discovery")

      lv |> element("button", "Scan Network") |> render_click()

      lv
      |> element("#auth-form")
      |> render_submit(%{username: "admin", password: "pass", id: "192.168.1.200"})

      lv
      |> element("#192\\.168\\.1\\.200 button", "View Details")
      |> render_click()

      refute has_element?(lv, "#auto-config-result")

      # only the steps supported by the camera are listed, all checked
      assert has_element?(lv, "#auto-config-steps input[value=date_time][checked]")
      assert has_element?(lv, "#auto-config-steps input[value=streams][checked]")
      refute has_element?(lv, "#auto-config-steps input[value=osd]")

      lv |> form("#auto-config-steps", %{steps: [""]}) |> render_change()
      assert has_element?(lv, "#auto-config-button[disabled]")

      # unknown steps are ignored
      render_change(lv, "select-auto-config-steps", %{steps: ["", "date_time", "unknown"]})
      refute has_element?(lv, "#auto-config-button[disabled]")
      refute has_element?(lv, "#auto-config-steps input[value=streams][checked]")

      # defaults to the browser timezone
      assert has_element?(lv, "#auto-config-form option[selected][value='Europe/Dublin']")

      html =
        lv
        |> element("#auto-config-form")
        |> render_submit(%{auto_config: %{timezone: "Mars/Olympus"}})

      assert html =~ "is invalid"
      refute has_element?(lv, "#auto-config-result")

      lv
      |> element("#auto-config-form")
      |> render_submit(%{auto_config: %{timezone: "Asia/Kolkata"}})

      assert eventually(fn -> has_element?(lv, "#auto-config-main_stream", "Success") end)
      assert has_element?(lv, "#auto-config-date_time", "Success")
      assert has_element?(lv, "#auto-config-sub_stream", "Failed")
      assert has_element?(lv, "#auto-config-sub_stream details pre", "boom")
      assert has_element?(lv, "#auto-config-third_stream", "Skipped")
      # not supported by the camera
      refute has_element?(lv, "#auto-config-image_settings")
      refute has_element?(lv, "#auto-config-osd")

      render_click(lv, "close-auto-config-result")
      refute has_element?(lv, "#auto-config-result")
    end
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(fun, attempts - 1)
    end
  end
end
