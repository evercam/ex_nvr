defmodule ExNVR.Devices.Cameras.HttpClient.MilesightTest do
  use ExUnit.Case, async: true

  alias ExNVR.Devices.Cameras.{
    DateTimeSettings,
    ImageSettings,
    OSD,
    RecordingSettings,
    RemoteRecording
  }

  alias ExNVR.Devices.Cameras.HttpClient.{Axis, Milesight}
  alias ExNVR.Devices.Cameras.HttpClient.Milesight.Timezone
  alias Plug.Conn

  @uuid "1ee4e962-bdb6-4339-b27e-2d43a8be1bdb"
  @opts [timezone: "Europe/Paris"]

  setup do
    bypass = Bypass.open()
    {:ok, bypass: bypass, url: "http://localhost:#{bypass.port}"}
  end

  describe "list_recordings/4" do
    test "fetch all pages", %{bypass: bypass, url: url} do
      Bypass.expect(bypass, "GET", "/vb.htm", fn conn ->
        query = URI.decode_query(conn.query_string)

        assert %{
                 "page" => "sdexplorer",
                 "use_sid" => "1",
                 "maintype" => "0",
                 "subtype" => "-1",
                 "time_start" => "2024-11-13 00:00:00",
                 "time_end" => "2024-11-13 11:59:59",
                 "iDisplayLength" => "100"
               } = query

        {rows, start} =
          case query["iDisplayStart"] do
            "0" ->
              refute Map.has_key?(query, "sid")
              {100, 0}

            "100" ->
              assert %{"sid" => "0", "uuid" => @uuid} = query
              {50, 100}
          end

        Conn.resp(conn, 200, search_response(start, rows, 150))
      end)

      assert {:ok, recordings} =
               Milesight.list_recordings(
                 url,
                 ~U[2024-11-12 23:00:00Z],
                 ~U[2024-11-13 10:59:59Z],
                 @opts
               )

      assert length(recordings) == 150

      assert %RemoteRecording{
               id: "120241113000000",
               start_date: ~U[2024-11-12 23:00:00Z],
               end_date: ~U[2024-11-12 23:00:59Z],
               size: 238_344,
               type: :schedule,
               priv_data: %{sid: "0", uuid: @uuid, index: "0"}
             } = hd(recordings)
    end

    test "search the period by half day windows", %{bypass: bypass, url: url} do
      Bypass.expect(bypass, "GET", "/vb.htm", fn conn ->
        # second window overlaps the last recording of the first one
        case URI.decode_query(conn.query_string) do
          %{"time_start" => "2024-11-13 00:00:00", "time_end" => "2024-11-13 12:00:00"} ->
            Conn.resp(conn, 200, search_response(0, 10, 10))

          %{"time_start" => "2024-11-13 12:00:00", "time_end" => "2024-11-13 23:59:59"} ->
            Conn.resp(conn, 200, search_response(9, 6, 6))
        end
      end)

      assert {:ok, recordings} =
               Milesight.list_recordings(
                 url,
                 ~U[2024-11-12 23:00:00Z],
                 ~U[2024-11-13 22:59:59Z],
                 @opts
               )

      assert length(recordings) == 15
      assert recordings == Enum.uniq_by(recordings, & &1.id)
    end

    test "return empty list when no recordings", %{bypass: bypass, url: url} do
      Bypass.expect(bypass, "GET", "/vb.htm", fn conn ->
        Conn.resp(
          conn,
          200,
          ~s({"sEcho": 0, "iTotalRecords": 0, "iTotalDisplayRecords": 0, "aaData": []})
        )
      end)

      assert {:ok, []} =
               Milesight.list_recordings(
                 url,
                 ~U[2024-11-12 23:00:00Z],
                 ~U[2024-11-13 22:59:59Z],
                 @opts
               )
    end

    test "return error on http failure", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "GET", "/vb.htm", &Conn.resp(&1, 404, "not found"))

      assert {:error, {404, "not found"}} =
               Milesight.list_recordings(
                 url,
                 ~U[2024-11-12 23:00:00Z],
                 ~U[2024-11-13 22:59:59Z],
                 @opts
               )
    end
  end

  @tag :tmp_dir
  test "download_recording/4", %{bypass: bypass, url: url, tmp_dir: tmp_dir} do
    recording = recording()

    Bypass.expect_once(bypass, "GET", "/dataloader.cgi", fn conn ->
      assert conn.query_string =~ "starttime=2024-11-13+09%3A06%3A32"

      assert URI.decode_query(conn.query_string) == %{
               "dw" => "sd",
               "filename" => "120241113090632",
               "starttime" => "2024-11-13 09:06:32",
               "endtime" => "2024-11-13 09:06:39",
               "index" => "1",
               "sid" => "0",
               "uuid" => @uuid
             }

      Conn.resp(conn, 200, <<0, 1, 2, 3>>)
    end)

    dest = Path.join(tmp_dir, "recording.mp4")
    assert :ok = Milesight.download_recording(url, recording, dest, @opts)
    assert File.read!(dest) == <<0, 1, 2, 3>>
  end

  @tag :tmp_dir
  test "download_recording/4 with digest auth", %{bypass: bypass, url: url, tmp_dir: tmp_dir} do
    Bypass.expect(bypass, "GET", "/dataloader.cgi", fn conn ->
      case Conn.get_req_header(conn, "authorization") do
        ["Digest " <> _rest] ->
          Conn.resp(conn, 200, <<0, 1, 2, 3>>)

        _other ->
          conn
          |> Conn.put_resp_header(
            "www-authenticate",
            ~s(Digest qop="auth", realm="IPNC", nonce="abc")
          )
          |> Conn.resp(401, "unauthorized")
      end
    end)

    dest = Path.join(tmp_dir, "recording.mp4")
    opts = @opts ++ [username: "admin", password: "pass"]

    assert :ok = Milesight.download_recording(url, recording(), dest, opts)
    assert File.read!(dest) == <<0, 1, 2, 3>>
  end

  @tag :tmp_dir
  test "download_recording/4 returns error", %{bypass: bypass, url: url, tmp_dir: tmp_dir} do
    Bypass.expect_once(bypass, "GET", "/dataloader.cgi", &Conn.resp(&1, 404, "not found"))

    dest = Path.join(tmp_dir, "recording.mp4")

    assert {:error, {404, "not found"}} =
             Milesight.download_recording(url, recording(), dest, @opts)

    refute File.exists?(dest)
  end

  describe "set_image_settings/3" do
    test "set brightness, contrast and saturation", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "POST", "/cgi-bin/operator/operator.cgi", fn conn ->
        assert %{"action" => "set.camera.setting"} = URI.decode_query(conn.query_string)
        {:ok, body, conn} = Conn.read_body(conn)

        assert %{"brightness" => 50, "contrast" => 65, "colorSaturation" => 60} ==
                 Jason.decode!(body)

        Conn.resp(conn, 200, ~s({"setState": "succeed"}))
      end)

      settings = %ImageSettings{brightness: 50, contrast: 65, saturation: 60}
      assert :ok = Milesight.set_image_settings(url, settings, [])
    end

    test "return error on http failure", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "POST", "/cgi-bin/operator/operator.cgi", fn conn ->
        Conn.resp(conn, 401, "unauthorized")
      end)

      assert {:error, {401, "unauthorized"}} =
               Milesight.set_image_settings(url, %ImageSettings{brightness: 50}, [])
    end

    test "enable lens distortion correction", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "GET", "/cgi-bin/operator/operator.cgi", fn conn ->
        assert %{"action" => "get.cap.image"} = URI.decode_query(conn.query_string)

        Conn.resp(
          conn,
          200,
          ~s({"defogMode": {"Off": 0, "On": 1}, "distortCorrect": {"Off": 0, "On": 1}})
        )
      end)

      Bypass.expect_once(bypass, "POST", "/cgi-bin/operator/operator.cgi", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        assert %{"brightness" => 50, "distortCorrect" => 1} == Jason.decode!(body)
        Conn.resp(conn, 200, ~s({"setState": "succeed"}))
      end)

      settings = %ImageSettings{brightness: 50, ldc: true}
      assert :ok = Milesight.set_image_settings(url, settings, [])
    end

    test "skip lens distortion correction on unsupported models", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "GET", "/cgi-bin/operator/operator.cgi", fn conn ->
        assert %{"action" => "get.cap.image"} = URI.decode_query(conn.query_string)
        Conn.resp(conn, 200, ~s({"defogMode": {"Off": 0, "On": 1}}))
      end)

      Bypass.expect_once(bypass, "POST", "/cgi-bin/operator/operator.cgi", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        assert %{"brightness" => 50} == Jason.decode!(body)
        Conn.resp(conn, 200, ~s({"setState": "succeed"}))
      end)

      settings = %ImageSettings{brightness: 50, ldc: true}
      assert :ok = Milesight.set_image_settings(url, settings, [])
    end
  end

  test "set_osd/3 updates all streams", %{bypass: bypass, url: url} do
    Bypass.expect(bypass, "GET", "/cgi-bin/operator/operator.cgi", fn conn ->
      assert %{"action" => "get.video.advanced"} = URI.decode_query(conn.query_string)
      Conn.resp(conn, 200, osd_response())
    end)

    Bypass.expect_once(bypass, "POST", "/cgi-bin/operator/operator.cgi", fn conn ->
      assert %{"action" => "set.video.advanced"} = URI.decode_query(conn.query_string)
      {:ok, body, conn} = Conn.read_body(conn)

      assert %{"osdInfoList" => streams} = Jason.decode!(body)
      assert Enum.map(streams, & &1["streamIndex"]) == [0, 1, 2]

      for stream <- streams do
        assert %{
                 "osdTextPosition" => 0,
                 "osdDateTimePosition" => 0,
                 "osdDateTimeFormat" => 2,
                 "osdFontSize" => 0,
                 "osdDateTimeEnable" => 1,
                 "osdString" => "Network Camera",
                 "osdFontColor" => "255:255:255"
               } = stream

        refute Map.has_key?(stream, "cropRoiEnable")
      end

      Conn.resp(conn, 200, ~s({"setState": "succeed"}))
    end)

    osd = %OSD{position: :top_left, date_format: :dmy, font_size: :smallest}
    assert :ok = Milesight.set_osd(url, osd, [])
  end

  describe "set_date_time/3" do
    test "set timezone and NTP server", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "POST", "/cgi-bin/admin/admin.cgi", fn conn ->
        assert %{"action" => "set.system.datetime"} = URI.decode_query(conn.query_string)
        {:ok, body, conn} = Conn.read_body(conn)

        assert %{
                 "timeZoneTz" => "UTC6",
                 "zoneNameTz" => "USA",
                 "dayLight" => 1,
                 "timeType" => 0,
                 "ntpServer" => "time1.google.com",
                 "ntpSyncEnable" => 1,
                 "ntpInterval" => 60
               } == Jason.decode!(body)

        Conn.resp(conn, 200, ~s({"setState": "succeed"}))
      end)

      settings = %DateTimeSettings{timezone: "US/Central", ntp_server: "time1.google.com"}
      assert :ok = Milesight.set_date_time(url, settings, [])
    end

    test "unsupported timezone", %{url: url} do
      settings = %DateTimeSettings{timezone: "Asia/Kabul", ntp_server: "time1.google.com"}

      assert {:error, {:unsupported_timezone, "Asia/Kabul"}} =
               Milesight.set_date_time(url, settings, [])
    end
  end

  test "find Milesight timezone" do
    for {timezone, expected} <- [
          {"US/Central", {"UTC6", "USA", true}},
          {"America/Winnipeg", {"UTC6", "CAN", true}},
          {"Pacific/Honolulu", {"UTC10", "USA", false}},
          {"America/Adak", {"UTC10", "USA2", true}},
          {"Europe/Dublin", {"UTC0", "IRL", true}},
          {"Europe/London", {"UTC0", "GBR", true}},
          {"Europe/Paris", {"UTC-1", "FRA", true}},
          {"Asia/Kolkata", {"UTC-5:30", "IND", false}},
          {"Asia/Shanghai", {"UTC-8", "CHN", false}},
          {"Australia/Sydney", {"UTC-10", "AUS", true}},
          # same rules as another country
          {"Europe/Andorra", {"UTC-1", "ALB", true}},
          # no DST, any zone with the same offset
          {"America/Phoenix", {"UTC7", "USA", false}},
          # Milesight Paraguay zone is outdated (UTC-4)
          {"America/Asuncion", {"UTC3", "ARG", false}}
        ] do
      assert {:ok, ^expected} = Timezone.find(timezone), "timezone: #{timezone}"
    end

    assert {:ok, {"UTC0", _zone, false}} = Timezone.find("UTC")
    assert :error = Timezone.find("Asia/Kabul")
    assert :error = Timezone.find("Mars/Olympus")
  end

  describe "sd_card_status/2" do
    for {status, disk_status, expected} <- [
          {0, 2, :not_inserted},
          {8, 1, :bad},
          {3, 0, :unformatted},
          {3, 1, :ready},
          {3, 3, :formatting},
          {3, 4, :bad},
          {3, 5, :unavailable}
        ] do
      test "sdcardStatus: #{status}, sdcardDiskStatus: #{disk_status}", %{
        bypass: bypass,
        url: url
      } do
        Bypass.expect_once(bypass, "GET", "/cgi-bin/operator/operator.cgi", fn conn ->
          assert %{"action" => "get.storage.settings"} = URI.decode_query(conn.query_string)

          body =
            Jason.encode!(%{
              sdcardStatus: unquote(status),
              sdcardDiskStatus: unquote(disk_status),
              nasList: []
            })

          Conn.resp(conn, 200, body)
        end)

        assert {:ok, unquote(expected)} = Milesight.sd_card_status(url, [])
      end
    end

    test "return error on http failure", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "GET", "/cgi-bin/operator/operator.cgi", fn conn ->
        Conn.resp(conn, 401, "unauthorized")
      end)

      assert {:error, {401, "unauthorized"}} = Milesight.sd_card_status(url, [])
    end
  end

  test "format_sd_card/2 formats the SD card as ext4", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/cgi-bin/operator/operator.cgi", fn conn ->
      assert %{"action" => "set.storage.format"} = URI.decode_query(conn.query_string)
      {:ok, body, conn} = Conn.read_body(conn)
      assert %{"index" => 0, "type" => 1} == Jason.decode!(body)
      Conn.resp(conn, 200, "{}")
    end)

    assert :ok = Milesight.format_sd_card(url, [])
  end

  test "set_recording_settings/3 records the main stream 24/7", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "POST", "/cgi-bin/operator/operator.cgi", fn conn ->
      assert %{"action" => "set.record.settings"} = URI.decode_query(conn.query_string)
      {:ok, body, conn} = Conn.read_body(conn)

      assert %{
               "recycleStorageEnable" => 1,
               "streamType" => 0,
               "scheduleList" => schedules
             } = Jason.decode!(body)

      assert schedules == Enum.map(0..6, &%{"scheduleIndex" => &1, "schedule" => "00:00:24:00;"})

      Conn.resp(conn, 200, "{}")
    end)

    assert :ok = Milesight.set_recording_settings(url, %RecordingSettings{}, [])
  end

  test "other vendors are not implemented", %{url: url} do
    assert {:error, :not_implemented} =
             Axis.list_recordings(url, DateTime.utc_now(), DateTime.utc_now(), [])

    assert {:error, :not_implemented} =
             Axis.download_recording(url, %RemoteRecording{}, "/tmp/x.mp4", [])

    assert {:error, :not_implemented} = Axis.set_image_settings(url, %ImageSettings{}, [])
    assert {:error, :not_implemented} = Axis.set_osd(url, %OSD{}, [])
    assert {:error, :not_implemented} = Axis.set_date_time(url, %DateTimeSettings{}, [])
    assert {:error, :not_implemented} = Axis.sd_card_status(url, [])
    assert {:error, :not_implemented} = Axis.format_sd_card(url, [])
    assert {:error, :not_implemented} = Axis.set_recording_settings(url, %RecordingSettings{}, [])
    assert {:error, :not_implemented} = Axis.firmware_info(url, [])
    assert {:error, :not_implemented} = Axis.upgrade_firmware(url, "/tmp/firmware", [])
  end

  test "firmware_info/2 parses the upgrade info", %{bypass: bypass, url: url} do
    Bypass.expect_once(bypass, "GET", "/cgi-bin/admin/admin.cgi", fn conn ->
      assert %{"action" => "get.upgrade.info"} = URI.decode_query(conn.query_string)

      body = %{
        "upgradeInfo" =>
          "platform=52&AIType=0&softversion=52.8.0.4-r2-a1&apptype=0&hardware=V1.0&model=SP111&actived=0"
      }

      Conn.resp(conn, 200, Jason.encode!(body))
    end)

    assert {:ok, %{platform: "52", version: "52.8.0.4-r2-a1", model: "SP111"}} =
             Milesight.firmware_info(url, [])
  end

  @tag :tmp_dir
  test "upgrade_firmware/3 keeps the config and uploads the file", %{
    bypass: bypass,
    url: url,
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "firmware")
    File.write!(path, "firmware content")

    Bypass.expect_once(bypass, "GET", "/vb.htm", fn conn ->
      assert conn.query_string == "keepconfig=1"
      Conn.resp(conn, 200, "OK keepconfig")
    end)

    # the file must be sent once, already authenticated
    Bypass.expect_once(bypass, "GET", "/update.cgi", fn conn ->
      conn
      |> Conn.put_resp_header(
        "www-authenticate",
        ~s(Digest qop="auth", realm="IPNC", nonce="abc")
      )
      |> Conn.resp(401, "")
    end)

    Bypass.expect_once(bypass, "POST", "/update.cgi", fn conn ->
      assert ["Digest " <> digest] = Conn.get_req_header(conn, "authorization")
      assert digest =~ ~s(uri="/update.cgi")
      assert digest =~ ~s(nonce="abc")

      assert ["multipart/form-data; boundary=" <> boundary] =
               Conn.get_req_header(conn, "content-type")

      {:ok, body, conn} = Conn.read_body(conn)
      assert Conn.get_req_header(conn, "content-length") == [to_string(byte_size(body))]

      assert body ==
               "--#{boundary}\r\n" <>
                 ~s(Content-Disposition: form-data; name="file"; filename="msfimage.bin"\r\n) <>
                 "Content-Type: application/octet-stream\r\n\r\n" <>
                 "firmware content\r\n--#{boundary}--\r\n"

      Conn.resp(conn, 200, "{errcode:0}")
    end)

    assert :ok =
             Milesight.upgrade_firmware(url, path,
               username: "admin",
               password: "pass",
               filename: "msfimage.bin"
             )
  end

  @tag :tmp_dir
  test "upgrade_firmware/3 rejected by the camera", %{bypass: bypass, url: url, tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "firmware")
    File.write!(path, "firmware content")

    Bypass.expect_once(bypass, "GET", "/vb.htm", &Conn.resp(&1, 200, "OK keepconfig"))

    # not JSON despite its content type
    reply = fn conn ->
      conn
      |> Conn.put_resp_content_type("application/json")
      |> Conn.resp(200, ~s({errcode:-1,msg:"failed"}))
    end

    Bypass.expect_once(bypass, "GET", "/update.cgi", reply)
    Bypass.expect_once(bypass, "POST", "/update.cgi", reply)

    assert {:error, {:upgrade_failed, ~s({errcode:-1,msg:"failed"})}} =
             Milesight.upgrade_firmware(url, path, [])
  end

  defp osd_response do
    stream = %{
      "osdEnable" => 0,
      "osdString" => "Network Camera",
      "osdDateTimeEnable" => 0,
      "osdFontSize" => 2,
      "osdFontColor" => "255:255:255",
      "osdBackgroundEnable" => 0,
      "osdBackgroundColor" => "0:0:0",
      "osdTextPosition" => 2,
      "osdDateTimePosition" => 3,
      "osdDateTimeFormat" => 0,
      "cropRoiEnable" => 0
    }

    Jason.encode!(%{
      "osdInfoList" => Enum.map(0..2, &Map.put(stream, "streamIndex", &1)),
      "osdZoomTime" => 5
    })
  end

  defp recording do
    %RemoteRecording{
      id: "120241113090632",
      start_date: ~U[2024-11-13 08:06:32Z],
      end_date: ~U[2024-11-13 08:06:39Z],
      priv_data: %{sid: "0", uuid: @uuid, index: "1"}
    }
  end

  defp search_response(start, count, total) do
    base = ~N[2024-11-13 00:00:00]

    rows =
      Enum.map(start..(start + count - 1), fn idx ->
        start_time = NaiveDateTime.add(base, idx * 60)
        end_time = NaiveDateTime.add(start_time, 59)

        [
          "1" <> Calendar.strftime(start_time, "%Y%m%d%H%M%S"),
          NaiveDateTime.to_string(start_time),
          NaiveDateTime.to_string(end_time),
          "1",
          "238344",
          "0&#{@uuid}",
          "0"
        ]
      end)

    JSON.encode!(%{
      "sEcho" => 0,
      "iTotalRecords" => total,
      "iTotalDisplayRecords" => count,
      "aaData" => rows
    })
  end

  describe "activation_status/2" do
    test "inactive camera", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "GET", "/activationData", fn conn ->
        assert conn.query_string =~ ~r/^JSON&company.*&activestatus&pwdstrengthtype$/
        Conn.resp(conn, 200, ~s({"config_par":[{"activestatus":"0"}]}))
      end)

      assert {:ok, :inactive} = Milesight.activation_status(url, [])
    end

    test "active camera", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "GET", "/activationData", fn conn ->
        Conn.resp(conn, 200, ~s({"config_par":[{"activestatus":"1"}]}))
      end)

      assert {:ok, :active} = Milesight.activation_status(url, [])
    end

    test "unauthorized or unknown reply", %{bypass: bypass, url: url} do
      Bypass.expect(bypass, "GET", "/activationData", &Conn.resp(&1, 401, "Unauthorized"))
      assert {:ok, :active} = Milesight.activation_status(url, [])

      Bypass.expect(bypass, "GET", "/activationData", &Conn.resp(&1, 200, "<html></html>"))
      assert {:ok, :active} = Milesight.activation_status(url, [])
    end
  end

  describe "activate/3" do
    @aes_key "4DEE3257E9E599A0C1368621B961C5A2"
    @iv "0123456789ABCDEF"

    test "sets the admin password", %{bypass: bypass, url: url} do
      password = "Pass+word1/="
      expect_challenge(bypass)

      Bypass.expect_once(bypass, "GET", "/activedevice", fn conn ->
        ["Password=" <> encrypted, "KeyID=1754891583"] = String.split(conn.query_string, "&")

        plaintext =
          :crypto.crypto_one_time(
            :aes_256_cbc,
            @aes_key,
            @iv,
            encrypted |> String.replace("%2B", "+") |> Base.decode64!(),
            encrypt: false,
            padding: :pkcs_padding
          )

        assert plaintext == @aes_key <> password
        Conn.resp(conn, 200, activation_reply("Success", ""))
      end)

      assert :ok = Milesight.activate(url, password, [])
    end

    test "returns activation errors", %{bypass: bypass, url: url} do
      expect_challenge(bypass)

      Bypass.expect_once(bypass, "GET", "/activedevice", fn conn ->
        Conn.resp(conn, 200, activation_reply("Failed", ""))
      end)

      assert {:error, {:activation_failed, "Failed"}} = Milesight.activate(url, "Password1!", [])
    end

    test "rejects invalid challenge", %{bypass: bypass, url: url} do
      Bypass.expect_once(bypass, "GET", "/challenge", fn conn ->
        Conn.resp(conn, 200, activation_reply("not base64!", "1"))
      end)

      assert {:error, :invalid_challenge} = Milesight.activate(url, "Password1!", [])
    end

    defp expect_challenge(bypass) do
      Bypass.expect_once(bypass, "GET", "/challenge", fn conn ->
        "PublicKey=" <> public_key = conn.query_string
        modulus = public_key |> Base.decode64!() |> Base.decode64!() |> :binary.decode_unsigned()

        encrypted_key =
          :public_key.encrypt_public(@aes_key, {:RSAPublicKey, modulus, 3},
            rsa_padding: :rsa_pkcs1_padding
          )

        key = encrypted_key |> Base.encode16(case: :lower) |> Base.encode64()
        Conn.resp(conn, 200, activation_reply(key, "1754891583"))
      end)
    end

    defp activation_reply(key, key_id) do
      ~s(<?xml version="1.0" encoding="UTF-8"?><Challenge version="2.0" xmlns="http://www.milesight.com/ver20/XMLSchema">) <>
        "<key>#{key}</key><keyID>#{key_id}</keyID></Challenge>"
    end
  end
end
