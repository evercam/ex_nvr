defmodule ExNVR.Devices.Cameras.NetworkSettings do
  @moduledoc false

  import Bitwise

  @type t :: %__MODULE__{
          subnet: String.t(),
          gateway: String.t(),
          dns: String.t(),
          first_host: pos_integer()
        }

  # cameras get static addresses from `first_host` (e.g. 192.168.8.101)
  defstruct subnet: "192.168.8.0/24",
            gateway: "192.168.8.1",
            dns: "192.168.8.1",
            first_host: 101

  @spec prefix_length(t()) :: 0..32
  def prefix_length(%__MODULE__{subnet: subnet}) do
    {:ok, {_network, prefix}} = parse_subnet(subnet)
    prefix
  end

  @spec hosts(t()) :: Enumerable.t(String.t())
  def hosts(%__MODULE__{subnet: subnet, first_host: first_host}) do
    {:ok, {network, prefix}} = parse_subnet(subnet)

    (network + first_host)..(network + (1 <<< (32 - prefix)) - 2)//1
    |> Stream.map(&to_address/1)
  end

  @spec in_subnet?(String.t(), String.t()) :: boolean()
  def in_subnet?(subnet, address) do
    with {:ok, {network, prefix}} <- parse_subnet(subnet),
         {:ok, ip} <- to_integer(address) do
      (ip &&& mask(prefix)) == network
    else
      _error -> false
    end
  end

  defp parse_subnet(subnet) when is_binary(subnet) do
    with [address, prefix] <- String.split(subnet, "/"),
         {prefix, ""} when prefix in 0..32 <- Integer.parse(prefix),
         {:ok, ip} <- to_integer(address) do
      {:ok, {ip &&& mask(prefix), prefix}}
    else
      _error -> :error
    end
  end

  defp parse_subnet(_subnet), do: :error

  defp mask(prefix), do: 0xFFFFFFFF <<< (32 - prefix) &&& 0xFFFFFFFF

  defp to_integer(address) do
    case :inet.parse_ipv4strict_address(String.to_charlist(address)) do
      {:ok, {a, b, c, d}} ->
        <<ip::32>> = <<a, b, c, d>>
        {:ok, ip}

      _error ->
        :error
    end
  end

  defp to_address(ip) do
    <<a, b, c, d>> = <<ip::32>>
    {a, b, c, d} |> :inet.ntoa() |> to_string()
  end
end
