defmodule ExNVR.Nerves.RemoteConfigurer.Router do
  @moduledoc false

  require Logger

  alias ExNVR.Nerves.{RemoteConfigurer.Step, RUT, SystemSettings, Utils}
  alias ExNVR.RemoteConnection

  @router_username "admin"
  @lan_address "192.168.8.1"
  @nvr_host 100
  @camera_subnets ["192.168.5.1/24", "192.168.1.1/24", "192.168.0.1/24"]
  @reload_delay to_timeout(second: 20)
  @gateway_timeout to_timeout(minute: 1)
  @gateway_poll_interval to_timeout(second: 2)
  @exec_command ~c"f=/tmp/ex_nvr_router.sh; cat > $f && sh $f; s=$?; rm -f $f; exit $s"
  # detached, the router reboots once flashed
  @upgrade_script "(sleep 5; /etc/init.d/dfota start; rut_fota -f -s -k) </dev/null >/dev/null 2>&1 &"

  @spec configure(map()) :: Step.t()
  def configure(%{"default_password" => passwd}) do
    Logger.info("[RemoteConfigurer] start configuring router")
    curr_passwd = SystemSettings.get_settings().router.password

    if is_nil(curr_passwd) do
      Logger.info("[RemoteConfigurer] setting default router credentials")
      SystemSettings.update!(%{router: %{password: passwd, username: @router_username}})
    end

    curr_passwd = curr_passwd || passwd

    with {:ok, info} <- RUT.system_information(),
         info <- %{serial_number: info.serial, model: info.model},
         {:ok, new_config} <- RemoteConnection.push_and_wait("router-info", info),
         {:ok, output} <- do_configure(curr_passwd, new_config),
         :ok <- wait_for_new_lan(new_config["lan_address"] || @lan_address) do
      SystemSettings.update!(%{
        "router" => %{"password" => new_config["password"], "username" => @router_username}
      })

      Logger.info("""
      [RemoteConfigurer] Router configuration output:
      #{output}
      """)

      %Step{name: :configure_router, status: :ok}
    else
      {:error, reason} ->
        Logger.error("""
        [RemoteConfigurer] Router configuration failed:
        #{inspect(reason)}
        """)

        %Step{name: :configure_router, status: :error, reason: inspect(reason)}
    end
  end

  def configure(_) do
    Logger.warning("[RemoteConfigurer] No default password provided for router configuration")
    %Step{name: :configure_router, status: :error, reason: "no default password provided"}
  end

  @doc """
  Upgrade the router firmware when Teltonika has a newer one.

  The router reboots once flashed and may cut the NVR power through its relay,
  run it once the configuration is completed.
  """
  @spec upgrade_firmware() :: :ok | {:error, term()}
  def upgrade_firmware do
    with {:ok, info} <- RUT.system_information(),
         {:ok, latest} <- RUT.latest_firmware() do
      do_upgrade_firmware(info.fw_version, latest)
    end
  end

  defp do_upgrade_firmware(current, latest) when latest in [nil, ""] or latest == current do
    Logger.info("[RemoteConfigurer] Router firmware #{current} is up to date")
    :ok
  end

  defp do_upgrade_firmware(current, latest) do
    Logger.info("[RemoteConfigurer] Upgrade router firmware #{current} -> #{latest}")

    with {:ok, _output} <-
           ssh_exec(SystemSettings.get_settings().router.password, @upgrade_script) do
      :ok
    end
  end

  defp do_configure(password, new_config) do
    params = assigns_from_config(new_config, VintageNet.get(["interface", "eth0", "mac_address"]))

    script =
      :code.priv_dir(:ex_nvr_fw)
      |> Path.join("router/config.eex")
      |> EEx.eval_file(assigns: params)

    Logger.info("[RemoteConfigurer] Executing router configuration script")
    ssh_exec(password, script)
  end

  defp ssh_exec(password, script) do
    {:ok, ip_addr} = Utils.get_default_gateway()

    ssh_params = [
      user: ~c"root",
      password: to_charlist(password),
      user_interaction: false,
      silently_accept_hosts: true
    ]

    Logger.info("[RemoteConfigurer] Connecting to router at #{ip_addr} via SSH")

    with {:ok, ref} <- :ssh.connect(String.to_charlist(ip_addr), 22, ssh_params),
         {:ok, channel} <- :ssh_connection.session_channel(ref, 5000) do
      do_exec(ref, channel, script)
    end
  end

  # dropbear closes the connection on commands over 9000 bytes, the script goes through stdin
  defp do_exec(ref, channel, script) do
    case :ssh_connection.exec(ref, channel, @exec_command, :infinity) do
      :success ->
        with :ok <- :ssh_connection.send(ref, channel, script),
             :ok <- :ssh_connection.send_eof(ref, channel) do
          check_output(ref, channel)
        end

      :failure ->
        {:error, :exec_failed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_output(ref, channel, acc \\ <<>>) do
    receive do
      {:ssh_cm, ^ref, {:data, ^channel, _type, data}} ->
        check_output(ref, channel, <<acc::binary, data::binary>>)

      {:ssh_cm, ^ref, {:closed, ^channel}} ->
        {:ok, acc}

      {:ssh_cm, ^ref, {:exit_status, ^channel, status}} ->
        status = if status != 0, do: :error, else: :ok
        {status, acc}
    end
  end

  @doc false
  @spec assigns_from_config(map(), String.t() | nil) :: Keyword.t()
  def assigns_from_config(config, nvr_mac) do
    lan_address = config["lan_address"] || @lan_address
    lan_cidr = parse_subnet(lan_address <> "/24").cidr

    camera_subnets =
      (config["camera_subnets"] || @camera_subnets)
      |> Enum.map(&parse_subnet/1)
      |> Enum.reject(&(&1.cidr == lan_cidr))

    [
      wifi_password: config["password"],
      password: config["password"],
      timezone: config["timezone"] || "UTC",
      lan_address: lan_address,
      camera_subnets: camera_subnets,
      nvr_address: config["nvr_address"] || host_address(lan_address, @nvr_host),
      nvr_mac: nvr_mac,
      configure_wg?: config["private_key"] != nil,
      wg_private_key: config["private_key"],
      wg_public_key: config["public_key"],
      wg_address: config["peer_ip"],
      wg_server_ip: config["server_ip"],
      wg_server_public_key: config["server_public_key"]
    ]
  end

  @doc false
  @spec parse_subnet(String.t()) :: %{address: String.t(), netmask: String.t(), cidr: String.t()}
  def parse_subnet(subnet) do
    [address, prefix] = String.split(subnet, "/")
    prefix = String.to_integer(prefix)
    {:ok, {a, b, c, d}} = address |> String.to_charlist() |> :inet.parse_ipv4strict_address()

    <<network::bitstring-size(prefix), _host::bitstring>> = <<a, b, c, d>>
    host_size = 32 - prefix

    %{
      address: address,
      netmask: ntoa(<<-1::size(prefix), 0::size(host_size)>>),
      cidr: "#{ntoa(<<network::bitstring, 0::size(host_size)>>)}/#{prefix}"
    }
  end

  defp host_address(address, host) do
    {:ok, {a, b, c, _d}} = address |> String.to_charlist() |> :inet.parse_ipv4strict_address()
    "#{a}.#{b}.#{c}.#{host}"
  end

  defp ntoa(<<a, b, c, d>>), do: {a, b, c, d} |> :inet.ntoa() |> to_string()

  # the router keeps the old lease valid only if its old subnet is a camera subnet, renew to be safe
  defp wait_for_new_lan(lan_address) do
    Process.sleep(@reload_delay)

    Enum.reduce_while(1..2, {:error, :gateway_not_updated}, fn _attempt, error ->
      renew_lease()
      if wait_for_gateway(lan_address, @gateway_timeout), do: {:halt, :ok}, else: {:cont, error}
    end)
  end

  defp renew_lease do
    Logger.info("[RemoteConfigurer] Renewing eth0 DHCP lease after router LAN change")
    config = VintageNet.get_configuration("eth0")
    VintageNet.deconfigure("eth0", persist: false)
    VintageNet.configure("eth0", config, persist: false)
  end

  defp wait_for_gateway(_lan_address, timeout) when timeout <= 0, do: false

  defp wait_for_gateway(lan_address, timeout) do
    case Utils.get_default_gateway() do
      {:ok, ^lan_address} ->
        true

      _other ->
        Process.sleep(@gateway_poll_interval)
        wait_for_gateway(lan_address, timeout - @gateway_poll_interval)
    end
  end
end
