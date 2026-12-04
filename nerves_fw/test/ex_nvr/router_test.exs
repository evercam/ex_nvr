defmodule ExNVR.Nerves.RemoteConfigurer.RouterTest do
  use ExUnit.Case, async: true

  alias ExNVR.Nerves.RemoteConfigurer.Router

  @nvr_mac "aa:bb:cc:dd:ee:ff"

  test "parse_subnet/1" do
    assert %{address: "192.168.5.1", netmask: "255.255.255.0", cidr: "192.168.5.0/24"} =
             Router.parse_subnet("192.168.5.1/24")

    assert %{address: "10.1.2.3", netmask: "255.255.0.0", cidr: "10.1.0.0/16"} =
             Router.parse_subnet("10.1.2.3/16")
  end

  describe "assigns_from_config/2" do
    test "defaults" do
      assigns = Router.assigns_from_config(%{"password" => "pass"}, @nvr_mac)

      assert assigns[:lan_address] == "192.168.8.1"
      assert assigns[:nvr_address] == "192.168.8.100"
      assert assigns[:nvr_mac] == @nvr_mac

      assert Enum.map(assigns[:camera_subnets], & &1.cidr) == [
               "192.168.5.0/24",
               "192.168.1.0/24",
               "192.168.0.0/24"
             ]
    end

    test "skips the camera subnet used by the LAN" do
      assigns =
        Router.assigns_from_config(
          %{
            "lan_address" => "192.168.5.1",
            "camera_subnets" => ["192.168.5.1/24", "192.168.1.1/24"]
          },
          @nvr_mac
        )

      assert assigns[:nvr_address] == "192.168.5.100"
      assert Enum.map(assigns[:camera_subnets], & &1.cidr) == ["192.168.1.0/24"]
    end
  end

  test "renders the router script" do
    script = render(@nvr_mac)

    for {cidr, i} <- Enum.with_index(["192.168.5.0/24", "192.168.1.0/24", "192.168.0.0/24"]) do
      assert script =~ "uci set network.cam_net#{i}.device='br-lan'"
      assert script =~ "uci set firewall.cam_nat#{i}.dest_ip='#{cidr}'"
      assert script =~ "uci set firewall.cam_nat#{i}.target='MASQUERADE'"
    end

    assert script =~ "uci set network.cam_net0.ipaddr='192.168.5.1'"
    assert script =~ "uci set dhcp.lan.start='150'"
    assert script =~ "uci set dhcp.nvr.mac='#{@nvr_mac}'"
    assert script =~ "uci set dhcp.nvr.ip='192.168.8.100'"
    assert script =~ "uci set network.lan.ipaddr='192.168.8.1'"

    refute render(nil) =~ "dhcp.nvr=host"

    assert script =~ ~s("zoneName": "UTC", "gps_sync": "0")
    assert script =~ "[ -x /etc/init.d/vuci ] && /etc/init.d/vuci reload"

    # upgraded after the configuration is completed
    refute script =~ "fota"

    # the network reload is detached and last, it drops the SSH session
    last_line = script |> String.trim() |> String.split("\n") |> List.last()
    assert last_line =~ ~r/^\(sleep 5; \/etc\/init.d\/network reload;.*\) .*&$/
  end

  describe "upgrade_firmware/0" do
    setup do
      Mimic.copy(ExNVR.Nerves.RUT)

      Mimic.stub(ExNVR.Nerves.RUT, :system_information, fn ->
        {:ok, %{fw_version: "RUTX_R_00.07.11.3"}}
      end)

      :ok
    end

    test "skips an up to date firmware" do
      for latest <- ["RUTX_R_00.07.11.3", nil, ""] do
        Mimic.expect(ExNVR.Nerves.RUT, :latest_firmware, fn -> {:ok, latest} end)
        assert :ok = Router.upgrade_firmware()
      end
    end

    test "returns errors" do
      Mimic.expect(ExNVR.Nerves.RUT, :latest_firmware, fn -> {:error, :timeout} end)
      assert {:error, :timeout} = Router.upgrade_firmware()
    end
  end

  defp render(nvr_mac) do
    :code.priv_dir(:ex_nvr_fw)
    |> Path.join("router/config.eex")
    |> EEx.eval_file(assigns: Router.assigns_from_config(%{"password" => "pass"}, nvr_mac))
  end
end
