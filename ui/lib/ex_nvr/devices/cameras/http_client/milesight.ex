defmodule ExNVR.Devices.Cameras.HttpClient.Milesight do
  @moduledoc """
  Client for Milesight camera
  """

  use ExNVR.Devices.Cameras.HttpClient

  require Logger

  alias __MODULE__.Timezone

  alias ExNVR.Devices.Cameras.{
    DateTimeSettings,
    DeviceInfo,
    ImageSettings,
    OSD,
    RecordingSettings,
    RemoteRecording,
    StreamProfile
  }

  alias ExNVR.HTTP

  @admin_path "/cgi-bin/admin/admin.cgi"
  @operator_path "/cgi-bin/operator/operator.cgi"
  @lpr_path "/cgi-bin/operator/operator.cgi?action=get.lpr.lastdata&format=inf"
  @lpr_image_path "/LPR"
  @search_path "/vb.htm"
  @download_path "/dataloader.cgi"
  @update_path "/update.cgi"
  @page_size 100
  @activation_iv "0123456789ABCDEF"
  # the camera only answers the exact query sent by its web UI before login
  @activation_query "JSON&company&oemtitle&softversion&oemindex&JSON&softversion&JSON&oemdeflang&softversion" <>
                      "&company&oemtitle&JSON&productmodel&user.0-21&authority.0-21&privilege.0-21&JSON&enableanony" <>
                      "&oemlang&user.0-19&isnewuser.0-19&macplugin&activestatus&pwdstrengthtype"
  @osd_fields ~w(streamIndex osdEnable osdString osdTextPosition osdDateTimeEnable osdDateTimePosition
                 osdDateTimeFormat osdFontSize osdFontColor osdBackgroundEnable osdBackgroundColor)
  # the camera hangs when searching long periods
  @search_window_seconds 12 * 3600

  @impl true
  def fetch_lpr_event(url, opts) do
    full_url = url <> @lpr_path

    case HTTP.get(full_url, opts) do
      {:ok, %Req.Response{body: body, status: 200}} ->
        records = parse_response(body, opts)
        plates = fetch_plate_image(records, url, opts)
        {:ok, records, plates}

      {:ok, %{body: body, status: status}} ->
        {:error, {status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def device_info(url, opts) do
    url = url <> @admin_path <> "?action=get.system.information&format=json"

    HTTP.get(url, opts)
    |> handle_http_response(&parse_system_response/1)
  end

  @impl true
  def stream_profiles(url, opts) do
    url = url <> @operator_path <> "?action=get.video.general&format=json"

    HTTP.get(url, opts)
    |> handle_http_response(&parse_stream_profiles_response/1)
  end

  @impl true
  def set_stream_profile(url, %StreamProfile{} = profile, opts) do
    url = url <> @operator_path <> "?action=set.video.general&format=json"
    body = %{"streamList" => %{profile.name => map_stream_profile(profile)}}

    url
    |> HTTP.post(body, opts)
    |> handle_http_response(fn body ->
      case Jason.decode(body) do
        {:ok, parsed} -> parsed
        {:error, _reason} -> body
      end
    end)
  end

  @impl true
  def list_recordings(url, start_date, end_date, opts) do
    timezone = opts[:timezone] || "Etc/UTC"

    start_date
    |> search_windows(end_date)
    |> Enum.reduce_while({:ok, []}, fn {window_start, window_end}, {:ok, acc} ->
      params = [
        page: "sdexplorer",
        use_sid: 1,
        maintype: 0,
        subtype: -1,
        time_start: to_local_time(window_start, timezone),
        time_end: to_local_time(window_end, timezone),
        iDisplayLength: @page_size
      ]

      case search_recordings(url, params, 0, [], opts) do
        {:ok, rows} -> {:cont, {:ok, acc ++ rows}}
        error -> {:halt, error}
      end
    end)
    |> case do
      # recordings overlapping two windows are returned twice
      {:ok, rows} ->
        {:ok, rows |> Enum.map(&parse_recording(&1, timezone)) |> Enum.uniq_by(& &1.id)}

      error ->
        error
    end
  end

  @impl true
  def download_recording(url, %RemoteRecording{priv_data: priv_data} = recording, dest, opts) do
    timezone = opts[:timezone] || "Etc/UTC"

    query =
      URI.encode_query(
        dw: "sd",
        filename: recording.id,
        starttime: to_local_time(recording.start_date, timezone),
        endtime: to_local_time(recording.end_date, timezone),
        index: priv_data.index,
        sid: priv_data.sid,
        uuid: priv_data.uuid
      )

    case HTTP.download(url <> @download_path <> "?" <> query, dest, opts) do
      {:ok, %{status: 200}} ->
        :ok

      {:ok, %{status: status, body: body}} ->
        {:error, {status, body}}

      {:error, reason} ->
        File.rm(dest)
        {:error, reason}
    end
  end

  @impl true
  def set_image_settings(url, %ImageSettings{} = settings, opts) do
    body =
      %{
        brightness: settings.brightness,
        contrast: settings.contrast,
        colorSaturation: settings.saturation,
        distortCorrect: to_flag(settings.ldc)
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    with {:ok, body} <- reject_unsupported_ldc(body, url, opts),
         {:ok, _body} <-
           (url <> @operator_path <> "?action=set.camera.setting&format=json")
           |> HTTP.post(body, opts)
           |> handle_http_response(& &1) do
      :ok
    end
  end

  defp reject_unsupported_ldc(%{distortCorrect: _value} = body, url, opts) do
    (url <> @operator_path <> "?action=get.cap.image&format=json")
    |> HTTP.get(opts)
    |> handle_http_response(&decode_json/1)
    |> case do
      {:ok, %{"distortCorrect" => %{"On" => _value}}} -> {:ok, body}
      {:ok, _caps} -> {:ok, Map.delete(body, :distortCorrect)}
      error -> error
    end
  end

  defp reject_unsupported_ldc(body, _url, _opts), do: {:ok, body}

  defp to_flag(nil), do: nil
  defp to_flag(true), do: 1
  defp to_flag(false), do: 0

  @impl true
  def set_osd(url, %OSD{} = osd, opts) do
    url = url <> @operator_path

    osd_config = %{
      "osdTextPosition" => osd_position(osd.position),
      "osdDateTimePosition" => osd_position(osd.position),
      "osdDateTimeFormat" => osd_date_format(osd.date_format),
      "osdFontSize" => osd_font_size(osd.font_size),
      "osdDateTimeEnable" => 1
    }

    # read-modify-write, the camera requires all the stream fields
    with {:ok, %{"osdInfoList" => streams}} <-
           (url <> "?action=get.video.advanced&format=json")
           |> HTTP.get(opts)
           |> handle_http_response(&decode_json/1),
         body = %{"osdInfoList" => Enum.map(streams, &update_stream_osd(&1, osd_config))},
         {:ok, _body} <-
           (url <> "?action=set.video.advanced&format=json")
           |> HTTP.post(body, opts)
           |> handle_http_response(& &1) do
      :ok
    else
      {:ok, body} -> {:error, {:invalid_response, body}}
      error -> error
    end
  end

  @impl true
  def set_date_time(url, %DateTimeSettings{} = settings, opts) do
    case Timezone.find(settings.timezone) do
      {:ok, {timezone, zone_name, dst?}} ->
        body = %{
          timeZoneTz: timezone,
          zoneNameTz: zone_name,
          dayLight: if(dst?, do: 1, else: 0),
          timeType: 0,
          ntpServer: settings.ntp_server,
          ntpSyncEnable: 1,
          ntpInterval: 60
        }

        (url <> @admin_path <> "?action=set.system.datetime&format=json")
        |> HTTP.post(body, opts)
        |> handle_http_response(& &1)
        |> case do
          {:ok, _body} -> :ok
          error -> error
        end

      :error ->
        {:error, {:unsupported_timezone, settings.timezone}}
    end
  end

  @impl true
  def sd_card_status(url, opts) do
    (url <> @operator_path <> "?action=get.storage.settings&format=json")
    |> HTTP.get(opts)
    |> handle_http_response(&decode_json/1)
    |> case do
      {:ok, %{"sdcardStatus" => status, "sdcardDiskStatus" => disk_status}} ->
        {:ok, map_sd_card_status(status, disk_status)}

      {:ok, body} ->
        {:error, {:invalid_response, body}}

      error ->
        error
    end
  end

  @impl true
  def format_sd_card(url, opts) do
    # type 1 is ext4
    (url <> @operator_path <> "?action=set.storage.format&format=json")
    |> HTTP.post(%{index: 0, type: 1}, opts)
    |> handle_http_response(& &1)
    |> case do
      {:ok, _body} -> :ok
      error -> error
    end
  end

  @impl true
  def firmware_info(url, opts) do
    (url <> @admin_path <> "?action=get.upgrade.info&format=json")
    |> HTTP.get(opts)
    |> handle_http_response(&decode_json/1)
    |> case do
      {:ok, %{"upgradeInfo" => info}} when is_binary(info) ->
        info = URI.decode_query(info)
        {:ok, %{platform: info["platform"], version: info["softversion"], model: info["model"]}}

      {:ok, body} ->
        {:error, {:invalid_response, body}}

      error ->
        error
    end
  end

  @impl true
  def upgrade_firmware(url, path, opts) do
    keep_config = (url <> @search_path <> "?keepconfig=1") |> HTTP.get(opts)

    # same form as the camera web UI, the file is streamed instead of loaded in memory
    with {:ok, _body} <- handle_http_response(keep_config, & &1),
         {:ok, body} <-
           (url <> @update_path)
           |> HTTP.upload("file", path, opts)
           |> handle_http_response(& &1) do
      upgrade_result(body)
    end
  end

  # e.g. `{errcode:-1,msg:"failed"}`, not JSON
  defp upgrade_result(body) do
    case Regex.run(~r/errcode\s*:\s*(-?\d+)/, body) do
      [_match, code] when code != "0" -> {:error, {:upgrade_failed, body}}
      _success -> :ok
    end
  end

  @impl true
  def activation_status(url, _opts) do
    (url <> "/activationData?" <> @activation_query)
    |> Req.get(
      retry: false,
      receive_timeout: to_timeout(second: 5),
      connect_options: [timeout: to_timeout(second: 5)]
    )
    |> case do
      {:ok, %{status: 200, body: body}} -> {:ok, parse_activation_status(body)}
      {:ok, _response} -> {:ok, :active}
      error -> error
    end
  end

  # same exchange as the camera web UI
  @impl true
  def activate(url, password, _opts) do
    rsa_key = :public_key.generate_key({:rsa, 1024, 3})

    with {:ok, aes_key, key_id} <- activation_challenge(url, rsa_key),
         {:ok, body} <-
           activation_request(
             url <>
               "/activedevice?Password=#{encrypt_password(aes_key, password)}&KeyID=#{key_id}"
           ) do
      case xml_tag(body, "key") do
        "Success" -> :ok
        reason -> {:error, {:activation_failed, reason}}
      end
    end
  end

  @impl true
  def set_recording_settings(url, %RecordingSettings{schedule: :always} = settings, opts) do
    body = %{
      recycleStorageEnable: if(settings.overwrite, do: 1, else: 0),
      streamType: stream_type(settings.stream),
      scheduleList: Enum.map(0..6, &%{scheduleIndex: &1, schedule: "00:00:24:00;"})
    }

    (url <> @operator_path <> "?action=set.record.settings&format=json")
    |> HTTP.post(body, opts)
    |> handle_http_response(& &1)
    |> case do
      {:ok, _body} -> :ok
      error -> error
    end
  end

  @doc """
  Release the search session (sid & uuid) created by `list_recordings/4`.
  """
  @spec release_search_session(binary(), binary(), binary(), Keyword.t()) :: :ok | {:error, any()}
  def release_search_session(url, sid, uuid, opts) do
    (url <> @search_path <> "?closemsfshandle=#{sid};#{uuid}")
    |> HTTP.get(opts)
    |> handle_http_response(& &1)
    |> case do
      {:ok, _body} -> :ok
      error -> error
    end
  end

  defp search_windows(start_date, end_date) do
    Stream.unfold(start_date, fn window_start ->
      if DateTime.before?(window_start, end_date) do
        window_end =
          Enum.min([DateTime.add(window_start, @search_window_seconds), end_date], DateTime)

        {{window_start, window_end}, window_end}
      end
    end)
  end

  defp search_recordings(url, params, offset, acc, opts) do
    query = URI.encode_query(params ++ [iDisplayStart: offset])

    (url <> @search_path <> "?" <> query)
    |> HTTP.get(opts)
    |> handle_http_response(&decode_json/1)
    |> case do
      {:ok, %{"aaData" => [first_row | _rest] = rows} = response} ->
        acc = acc ++ rows

        if length(acc) >= Map.get(response, "iTotalRecords", 0) do
          {:ok, acc}
        else
          # reuse the search session for subsequent pages
          {sid, uuid} = search_session(first_row)
          params = Keyword.merge(params, sid: sid, uuid: uuid)
          search_recordings(url, params, offset + @page_size, acc, opts)
        end

      {:ok, _response} ->
        {:ok, acc}

      error ->
        error
    end
  end

  defp parse_recording([filename, start_time, end_time, type, size, param, index], timezone) do
    {sid, uuid} = search_session(param)

    %RemoteRecording{
      id: filename,
      start_date: from_local_time(start_time, timezone),
      end_date: from_local_time(end_time, timezone),
      size: String.to_integer(size),
      type: recording_type(type),
      priv_data: %{sid: sid, uuid: uuid, index: index}
    }
  end

  # param is "sid&uuid", or "plate&sid&uuid" for LPR snapshots
  defp search_session([_filename, _start, _end, _type, _size, param, _index]),
    do: search_session(param)

  defp search_session(param) do
    [sid, uuid] = param |> String.split("&") |> Enum.take(-2)
    {sid, uuid}
  end

  defp recording_type("1"), do: :schedule
  defp recording_type("2"), do: :alarm
  defp recording_type(_type), do: :unknown

  defp to_local_time(datetime, timezone) do
    datetime
    |> DateTime.shift_zone!(timezone)
    |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
  end

  defp from_local_time(time, timezone) do
    time
    |> NaiveDateTime.from_iso8601!()
    |> DateTime.from_naive!(timezone)
    |> DateTime.shift_zone!("Etc/UTC")
  end

  defp decode_json(body) when is_map(body), do: body

  defp decode_json(body) do
    # Fix invalid JSON with no value, e.g. {"key":, "other_key": "value"} => {"key": null, "other_key": "value"}
    body = Regex.replace(~r/:\s*(?=[,}])/, body, ": null")
    Jason.decode!(body)
  end

  defp parse_system_response(body) do
    response = Jason.decode!(body)

    %DeviceInfo{
      vendor: "Milesight Technology Co.,Ltd.",
      name: response["deviceName"],
      model: response["model"],
      serial: response["snCode"],
      firmware_version: response["firmwareVersion"]
    }
  end

  defp parse_stream_profiles_response(body) do
    response = Jason.decode!(body)

    mapper =
      fn name, stream_profile ->
        %StreamProfile{
          id: stream_profile["url"],
          name: name,
          enabled: stream_profile["enable"] != 0,
          video_config: %StreamProfile.VideoConfig{
            codec: profile_codec(stream_profile["profileCodec"]),
            codec_profile: profile(stream_profile["profileCodec"], stream_profile["profile"]),
            width: stream_profile["width"],
            height: stream_profile["height"],
            frame_rate: stream_profile["framerate"],
            bitrate: stream_profile["bitrate"],
            bitrate_mode: bitrate_mode(stream_profile["rateMode"]),
            gop: stream_profile["profileGop"],
            smart_codec: stream_profile["smartStreamEnable"] == 1
          }
        }
      end

    [
      mapper.("mainStream", get_in(response, ["streamList", "mainStream"])),
      mapper.("subStream", get_in(response, ["streamList", "subStream"])),
      mapper.("thirdStream", get_in(response, ["streamList", "thirdStream"]))
    ]
  end

  defp map_stream_profile(%StreamProfile{} = profile) do
    %{
      enable: if(profile.enabled, do: 1, else: 0),
      profileCodec: profile_codec_to_integer(profile.video_config.codec),
      profile: profile_profile_to_integer(profile.video_config.codec_profile),
      width: profile.video_config.width,
      height: profile.video_config.height,
      framerate: profile.video_config.frame_rate,
      bitrate: profile.video_config.bitrate,
      rateMode: bitrate_mode_to_integer(profile.video_config.bitrate_mode),
      profileGop: profile.video_config.gop,
      smartStreamEnable: if(profile.video_config.smart_codec, do: 1, else: 0)
    }
  end

  # only send the fields the camera web UI sends
  defp update_stream_osd(stream, osd_config) do
    stream
    |> Map.take(@osd_fields)
    |> Map.merge(osd_config)
  end

  defp parse_response(body, opts) do
    body
    |> String.split("\n")
    |> Enum.chunk_every(10, 10, :discard)
    |> Enum.map(&parse_entry/1)
    |> Enum.map(&rename_keys/1)
    |> Enum.map(fn record ->
      capture_time = parse_capture_time(record.capture_time, opts[:timezone])
      %{record | capture_time: capture_time}
    end)
    |> Enum.filter(fn record ->
      is_nil(opts[:last_event_timestamp]) ||
        DateTime.after?(record.capture_time, opts[:last_event_timestamp])
    end)
  end

  defp parse_entry(entry_lines) do
    entry_lines
    |> Enum.map(fn line ->
      [key, value] = String.split(line, "=", parts: 2)

      [key, value] = [
        String.replace(key, ~r/_(\d+)$/, "") |> String.to_atom(),
        String.trim(value)
      ]

      {key, value}
    end)
    |> Map.new()
  end

  defp rename_keys(entry) do
    %{
      capture_time: entry[:time],
      plate_number: entry[:plate],
      pic_name: entry[:path],
      direction: parse_direction(entry[:direction])
    }
  end

  defp parse_direction("1"), do: "in"
  defp parse_direction("2"), do: "away"
  defp parse_direction(_), do: "unknown"

  defp parse_capture_time(date_string, timezone) do
    [date, time] = String.split(date_string, " ")

    DateTime.new!(
      Date.from_iso8601!(date),
      Time.from_iso8601!(time),
      timezone
    )
    |> DateTime.shift_zone!("Etc/UTC")
  end

  defp fetch_plate_image(records, url, opts) do
    records
    |> Task.async_stream(&do_fetch_image(url, &1.pic_name, opts),
      on_timeout: :kill_task,
      max_concurrency: 4
    )
    |> Stream.map(fn
      {:ok, result} -> result
      {:exit, _value} -> nil
    end)
    |> Enum.to_list()
  end

  defp do_fetch_image(url, pic_image, opts) do
    url = "#{url}#{@lpr_image_path}/#{pic_image}"

    case HTTP.get(url, opts) do
      {:ok, %{status: 200, body: body}} -> body
      {:ok, response} -> log_error(url, response)
      {:error, reason} -> log_error(url, reason)
    end
  end

  defp log_error(url, reason) do
    Logger.error("""
    could not fetch lpr image
    url: #{url}
    reason: #{inspect(reason)}
    """)

    nil
  end

  defp profile_codec(0), do: :h264
  defp profile_codec(1), do: :mpeg4
  defp profile_codec(2), do: :mjpeg
  defp profile_codec(3), do: :h265
  defp profile_codec(_other), do: :unknown

  defp profile_codec_to_integer(:h264), do: 0
  defp profile_codec_to_integer(:mpeg4), do: 1
  defp profile_codec_to_integer(:mjpeg), do: 2
  defp profile_codec_to_integer(:h265), do: 3
  defp profile_codec_to_integer(_other), do: 0

  defp profile(0, 0), do: "base"
  defp profile(0, 1), do: "main"
  defp profile(0, 2), do: "high"
  defp profile(_codec, _other), do: nil

  defp profile_profile_to_integer("base"), do: 0
  defp profile_profile_to_integer("main"), do: 1
  defp profile_profile_to_integer("high"), do: 2
  defp profile_profile_to_integer(_other), do: 0

  defp bitrate_mode(0), do: :cbr
  defp bitrate_mode(1), do: :vbr
  defp bitrate_mode(_other), do: nil

  defp bitrate_mode_to_integer(:cbr), do: 0
  defp bitrate_mode_to_integer(:vbr), do: 1
  defp bitrate_mode_to_integer(_other), do: 0

  defp map_sd_card_status(0, _disk_status), do: :not_inserted
  defp map_sd_card_status(8, _disk_status), do: :bad
  defp map_sd_card_status(_status, 0), do: :unformatted
  defp map_sd_card_status(_status, 1), do: :ready
  defp map_sd_card_status(_status, 3), do: :formatting
  defp map_sd_card_status(_status, 4), do: :bad
  defp map_sd_card_status(_status, _disk_status), do: :unavailable

  defp stream_type(:main), do: 0
  defp stream_type(:sub), do: 1
  defp stream_type(:third), do: 2

  defp osd_position(:top_left), do: 0
  defp osd_position(:top_right), do: 1
  defp osd_position(:bottom_left), do: 2
  defp osd_position(:bottom_right), do: 3

  defp osd_date_format(:ymd), do: 0
  defp osd_date_format(:mdy), do: 1
  defp osd_date_format(:dmy), do: 2

  defp osd_font_size(:smallest), do: 0
  defp osd_font_size(:small), do: 1
  defp osd_font_size(:medium), do: 2
  defp osd_font_size(:large), do: 3
  defp osd_font_size(:largest), do: 4
  defp osd_font_size(:auto), do: 5

  defp parse_activation_status(body) do
    with {:ok, %{"config_par" => params}} when is_list(params) <- decode_activation_data(body),
         %{"activestatus" => status} when status not in ["1", 1] <-
           Enum.find(params, &(is_map(&1) and is_map_key(&1, "activestatus"))) do
      :inactive
    else
      _other -> :active
    end
  end

  defp decode_activation_data(body) when is_map(body), do: {:ok, body}
  defp decode_activation_data(body), do: Jason.decode(body)

  # the camera encrypts an AES key with our public key, the public key is base64 encoded twice
  defp activation_challenge(url, rsa_key) do
    {:RSAPrivateKey, _version, modulus, _exponent, _d, _p, _q, _e1, _e2, _coef, _other} = rsa_key
    public_key = modulus |> :binary.encode_unsigned() |> Base.encode64() |> Base.encode64()

    with {:ok, body} <- activation_request(url <> "/challenge?PublicKey=" <> public_key),
         key when is_binary(key) <- xml_tag(body, "key"),
         key_id when is_binary(key_id) <- xml_tag(body, "keyID"),
         {:ok, hex} <- Base.decode64(key),
         {:ok, encrypted_key} <-
           hex |> String.pad_leading(256, "0") |> Base.decode16(case: :mixed),
         {:ok, aes_key} <- decrypt_aes_key(encrypted_key, rsa_key) do
      {:ok, aes_key, key_id}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_challenge}
    end
  end

  defp decrypt_aes_key(encrypted_key, rsa_key) do
    case :public_key.decrypt_private(encrypted_key, rsa_key, rsa_padding: :rsa_pkcs1_padding) do
      aes_key when byte_size(aes_key) in [16, 24, 32] -> {:ok, aes_key}
      _other -> {:error, :invalid_challenge}
    end
  rescue
    _error -> {:error, :invalid_challenge}
  end

  # the web UI prepends the AES key to the password and only escapes "+"
  defp encrypt_password(aes_key, password) do
    :crypto.crypto_one_time(
      aes_cipher(byte_size(aes_key)),
      aes_key,
      @activation_iv,
      aes_key <> password,
      encrypt: true,
      padding: :pkcs_padding
    )
    |> Base.encode64()
    |> String.replace("+", "%2B")
  end

  defp aes_cipher(16), do: :aes_128_cbc
  defp aes_cipher(24), do: :aes_192_cbc
  defp aes_cipher(32), do: :aes_256_cbc

  defp activation_request(url), do: url |> HTTP.get() |> handle_http_response(& &1)

  defp xml_tag(body, tag) when is_binary(body) do
    case Regex.run(~r"<#{tag}>(.*?)</#{tag}>"s, body, capture: :all_but_first) do
      [value] -> value
      nil -> nil
    end
  end

  defp xml_tag(_body, _tag), do: nil

  defp handle_http_response({:ok, %{status: status, body: body}}, parser_fn)
       when status >= 200 and status < 300 do
    {:ok, parser_fn.(body)}
  end

  defp handle_http_response({:ok, %{status: status, body: body}}, _parser_fn),
    do: {:error, {status, body}}

  defp handle_http_response(error, _parser_fn), do: error
end
