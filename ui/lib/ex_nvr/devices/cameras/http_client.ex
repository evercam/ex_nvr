defmodule ExNVR.Devices.Cameras.HttpClient do
  @moduledoc false

  alias ExNVR.Devices.Cameras.{
    DateTimeSettings,
    DeviceInfo,
    ImageSettings,
    OSD,
    RecordingSettings,
    RemoteRecording,
    StreamProfile
  }

  @type sd_card_status ::
          :not_inserted | :unformatted | :formatting | :ready | :bad | :unavailable

  @type firmware_info :: %{platform: String.t(), version: String.t(), model: String.t()}
  @type activation_status :: :active | :inactive

  @type url :: binary()
  @type camera_opts :: Keyword.t()
  @type error :: {:error, {status :: non_neg_integer(), resp :: any()}} | {:error, any()}

  @doc """
  Fetch LPR (Detected License Plate) events from the camera.
  """
  @callback fetch_lpr_event(url(), camera_opts()) :: {:ok, [map()], [binary() | nil]} | error()

  @doc """
  Fetch basic camera information
  """
  @callback device_info(url(), camera_opts()) :: {:ok, DeviceInfo.t()} | error()

  @doc """
  Fetch stream profiles from camera.
  """
  @callback stream_profiles(url(), camera_opts()) :: {:ok, [StreamProfile.t()]} | error()

  @doc """
  Set stream profile on camera.
  """
  @callback set_stream_profile(url(), StreamProfile.t(), camera_opts()) :: {:ok, map()} | error()

  @doc """
  List recordings stored on the camera (e.g. SD card) between the given dates.
  """
  @callback list_recordings(url(), DateTime.t(), DateTime.t(), camera_opts()) ::
              {:ok, [RemoteRecording.t()]} | error()

  @doc """
  Download a recording stored on the camera to the given file path.
  """
  @callback download_recording(url(), RemoteRecording.t(), Path.t(), camera_opts()) ::
              :ok | error()

  @doc """
  Set image settings (brightness, contrast, saturation).
  """
  @callback set_image_settings(url(), ImageSettings.t(), camera_opts()) :: :ok | error()

  @doc """
  Set the OSD (date/time overlay) on all the streams of the camera.
  """
  @callback set_osd(url(), OSD.t(), camera_opts()) :: :ok | error()

  @doc """
  Set the timezone and synchronize the date & time with an NTP server.
  """
  @callback set_date_time(url(), DateTimeSettings.t(), camera_opts()) :: :ok | error()

  @doc """
  Get the status of the SD card.
  """
  @callback sd_card_status(url(), camera_opts()) :: {:ok, sd_card_status()} | error()

  @doc """
  Format the SD card, the camera may continue formatting after the call returns.
  """
  @callback format_sd_card(url(), camera_opts()) :: :ok | error()

  @doc """
  Set the recording settings on the camera storage.
  """
  @callback set_recording_settings(url(), RecordingSettings.t(), camera_opts()) :: :ok | error()

  @doc """
  Get the current firmware of the camera.
  """
  @callback firmware_info(url(), camera_opts()) :: {:ok, firmware_info()} | error()

  @doc """
  Upload a firmware file to the camera, keeping its configuration.

  The camera reboots after the upgrade.
  """
  @callback upgrade_firmware(url(), Path.t(), camera_opts()) :: :ok | error()

  @doc """
  Check if the camera is activated, factory-new cameras may have no password until activated.
  """
  @callback activation_status(url(), camera_opts()) :: {:ok, activation_status()} | error()

  @doc """
  Activate the camera by setting the admin password.
  """
  @callback activate(url(), password :: String.t(), camera_opts()) :: :ok | error()

  @optional_callbacks fetch_lpr_event: 2,
                      device_info: 2,
                      stream_profiles: 2,
                      set_stream_profile: 3,
                      list_recordings: 4,
                      download_recording: 4,
                      set_image_settings: 3,
                      set_osd: 3,
                      set_date_time: 3,
                      sd_card_status: 2,
                      format_sd_card: 2,
                      set_recording_settings: 3,
                      firmware_info: 2,
                      upgrade_firmware: 3,
                      activation_status: 2,
                      activate: 3

  defmacro __using__(_opts) do
    quote location: :keep do
      @behaviour ExNVR.Devices.Cameras.HttpClient

      @impl true
      def fetch_lpr_event(_url, _opts), do: {:error, :not_implemented}

      @impl true
      def device_info(_url, _opts), do: {:error, :not_implemented}

      @impl true
      def stream_profiles(_url, _opts), do: {:error, :not_implemented}

      @impl true
      def set_stream_profile(_url, _profile, _opts), do: {:error, :not_implemented}

      @impl true
      def list_recordings(_url, _start_date, _end_date, _opts), do: {:error, :not_implemented}

      @impl true
      def download_recording(_url, _recording, _dest, _opts), do: {:error, :not_implemented}

      @impl true
      def set_image_settings(_url, _settings, _opts), do: {:error, :not_implemented}

      @impl true
      def set_osd(_url, _osd, _opts), do: {:error, :not_implemented}

      @impl true
      def set_date_time(_url, _settings, _opts), do: {:error, :not_implemented}

      @impl true
      def sd_card_status(_url, _opts), do: {:error, :not_implemented}

      @impl true
      def format_sd_card(_url, _opts), do: {:error, :not_implemented}

      @impl true
      def set_recording_settings(_url, _settings, _opts), do: {:error, :not_implemented}

      @impl true
      def firmware_info(_url, _opts), do: {:error, :not_implemented}

      @impl true
      def upgrade_firmware(_url, _path, _opts), do: {:error, :not_implemented}

      @impl true
      def activation_status(_url, _opts), do: {:error, :not_implemented}

      @impl true
      def activate(_url, _password, _opts), do: {:error, :not_implemented}

      defoverridable fetch_lpr_event: 2,
                     device_info: 2,
                     stream_profiles: 2,
                     set_stream_profile: 3,
                     list_recordings: 4,
                     download_recording: 4,
                     set_image_settings: 3,
                     set_osd: 3,
                     set_date_time: 3,
                     sd_card_status: 2,
                     format_sd_card: 2,
                     set_recording_settings: 3,
                     firmware_info: 2,
                     upgrade_firmware: 3,
                     activation_status: 2,
                     activate: 3
    end
  end
end
