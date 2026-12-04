# SPDX-FileCopyrightText: 2021 Frank Hunleth
# SPDX-FileCopyrightText: 2021 Matt Ludwigs
# SPDX-FileCopyrightText: 2026 James Harton
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule VintageNetQMI.Connection do
  @moduledoc """
  Establish an connection with the QMI device
  """

  use GenServer

  alias QMI.{DeviceManagement, NetworkAccess, WirelessData, WirelessDataAdmin}
  alias VintageNetQMI.Connection.Configuration
  alias VintageNetQMI.ServiceProvider

  require Logger

  @configuration_retry 30_000
  @default_3gpp_profile_index 1

  @typedoc """
  Options for to establish the connection

  `:apn` - The Access Point Name of the service provider
  """
  @type arg() :: {:service_provider, String.t()}

  @doc """
  Start the Connection server
  """
  @spec start_link([arg()]) :: GenServer.on_start()
  def start_link(args) do
    GenServer.start_link(__MODULE__, args, name: name(args[:ifname]))
  end

  defp name(ifname) do
    Module.concat(__MODULE__, ifname)
  end

  @doc """
  Process connection stats

  This will post the updated stats as properties.
  """
  @spec process_stats(VintageNet.ifname(), map()) :: :ok
  def process_stats(ifname, event_report_indication) do
    stats = Map.drop(event_report_indication, [:name])
    GenServer.cast(name(ifname), {:process_stats, stats})
  end

  @doc """
  Process a packet data session status change

  A session that ends is started again.
  """
  @spec packet_status_change(VintageNet.ifname(), map()) :: :ok
  def packet_status_change(ifname, %{status: status}) do
    GenServer.cast(name(ifname), {:packet_status, status})
  end

  @doc """
  Process a serving system change

  After a session ends, the modem attaching again is the moment to start it
  again.
  """
  @spec serving_system_change(VintageNet.ifname(), map()) :: :ok
  def serving_system_change(ifname, %{serving_system_ps_attach_state: attach_state}) do
    GenServer.cast(name(ifname), {:ps_attach_state, attach_state})
  end

  defp mobile_prop(ifname, key), do: ["interface", ifname, "mobile", key]

  @impl GenServer
  def init(args) do
    ifname = Keyword.fetch!(args, :ifname)
    providers = Keyword.fetch!(args, :service_providers)
    radio_technologies = Keyword.get(args, :radio_technologies)

    iccid_property = mobile_prop(ifname, "iccid")
    VintageNet.subscribe(iccid_property)
    iccid = VintageNet.get(iccid_property)

    state =
      %{
        ifname: ifname,
        qmi: VintageNetQMI.qmi_name(ifname),
        service_providers: providers,
        iccid: iccid,
        connect_retry_interval: 30_000,
        radio_technologies: radio_technologies,
        configuration: Configuration.new(),
        session_dropped?: false
      }
      |> try_to_configure_modem()
      |> maybe_start_try_to_connect_timer()

    {:ok, state}
  end

  defp try_to_configure_modem(state) do
    case Configuration.run_configurations(state.configuration, &try_run_configuration(&1, state)) do
      {:ok, updated_configuration} ->
        %{state | configuration: updated_configuration}

      {:error, reason, config_item, updated_config} ->
        Logger.warning(
          "[VintageNetQMI] Failed configuring modem: #{inspect(config_item)} for reason: #{inspect(reason)}"
        )

        _ = Process.send_after(self(), :try_to_configure, @configuration_retry)

        %{state | configuration: updated_config}
    end
  end

  defp try_run_configuration(:modem_online, state) do
    case DeviceManagement.set_operating_mode(state.qmi, :online) do
      {:error, :no_effect} -> :ok
      result -> result
    end
  end

  defp try_run_configuration(:raw_ip_data_port, state) do
    case bam_dmux_channel(state.ifname) do
      {:ok, channel} ->
        with {:ok, _data_format} <-
               WirelessDataAdmin.set_data_format(state.qmi,
                 link_layer_protocol: :raw_ip,
                 ul_aggregation_protocol: :disabled,
                 dl_aggregation_protocol: :disabled
               ) do
          WirelessData.bind_data_port(state.qmi, {:a2_mux_rmnet, channel})
        end

      :error ->
        :ok
    end
  end

  defp try_run_configuration(:radio_technologies_set, %{radio_technologies: rts})
       when rts in [nil, []] do
    :ok
  end

  defp try_run_configuration(:radio_technologies_set, state) do
    NetworkAccess.set_system_selection_preference(state.qmi,
      mode_preference: state.radio_technologies
    )
  end

  defp try_run_configuration(:reporting_connection_stats, state) do
    WirelessData.set_event_report(state.qmi)
  end

  @impl GenServer
  def handle_cast({:process_stats, stats}, state) do
    timestamp = System.monotonic_time()
    stats_with_timestamp = Map.put(stats, :timestamp, timestamp)

    PropertyTable.put(VintageNet, mobile_prop(state.ifname, "statistics"), stats_with_timestamp)

    {:noreply, state}
  end

  def handle_cast({:packet_status, :disconnected}, state) do
    Logger.info(
      "[VintageNetQMI] Data session ended. Holding #{state.ifname} down until it restarts"
    )

    set_link(state.ifname, "down")

    {:noreply, try_to_connect(%{state | session_dropped?: true})}
  end

  def handle_cast({:packet_status, _status}, state) do
    {:noreply, state}
  end

  def handle_cast({:ps_attach_state, :attached}, %{session_dropped?: true} = state) do
    {:noreply, try_to_connect(state)}
  end

  def handle_cast({:ps_attach_state, _attach_state}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(
        {VintageNet, ["interface", ifname, "mobile", "iccid"], _, new_iccid, _meta},
        %{ifname: ifname, iccid: old_iccid} = state
      )
      when new_iccid != old_iccid do
    new_state = %{state | iccid: new_iccid}

    {:noreply, try_to_connect(new_state)}
  end

  def handle_info(:try_to_configure, state) do
    new_state = try_to_configure_modem(state)

    _ =
      if Configuration.completely_configured?(new_state.configuration) do
        Process.send_after(self(), :try_to_connect, 1_000)
      end

    {:noreply, new_state}
  end

  def handle_info(:try_to_connect, state) do
    {:noreply, try_to_connect(state)}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  defp try_to_connect(state) do
    iccid = state.iccid
    providers = state.service_providers

    with :ok <- validate_iccid(iccid),
         {:ok, provider} <- ServiceProvider.select_provider_by_iccid(providers, iccid),
         PropertyTable.put(VintageNet, mobile_prop(state.ifname, "apn"), provider.apn),
         {:ok, profile_index} <- prepare_3gpp_profile(provider, state),
         :ok <- set_roaming_allowed_for_provider(provider, profile_index, state),
         {:ok, _} <-
           WirelessData.start_network_interface(state.qmi,
             apn: provider.apn,
             profile_3gpp_index: profile_index
           ) do
      Logger.info("[VintageNetQMI]: network started. Waiting on DHCP")
      report_serving_system(state)
      release_link(state)
    else
      {:error, :no_provider} ->
        Logger.warning(
          "[VintageNetQMI]: cannot select an APN to use from the configured service providers, check your configuration for VintageNet."
        )

        state

      {:error, :invalid_iccid} ->
        Logger.warning(
          "[VintageNetQMI] ICCID, #{inspect(iccid)}, is invalid. Waiting for a valid one."
        )

        state

      {:error, :no_effect} ->
        # no effect means that a network connection as already be established
        # so we don't need to try to connect again.
        release_link(state)

      {:error, reason} ->
        Logger.warning(
          "[VintageNetQMI]: could not connect for #{inspect(reason)}. Retrying in #{inspect(state.connect_retry_interval)} ms."
        )

        start_try_to_connect_timer(state)
    end
  end

  # Connectivity learns the serving system from indications, which only reach
  # a NAS client that existed when the modem registered. A modem that
  # registers before then would never be reported as connected.
  defp report_serving_system(state) do
    case NetworkAccess.get_serving_system(state.qmi) do
      {:ok, serving_system} ->
        VintageNetQMI.Connectivity.serving_system_change(state.ifname, serving_system)

      {:error, reason} ->
        Logger.warning("[VintageNetQMI] Could not get the serving system: #{inspect(reason)}")
    end
  end

  # A new session can come with a new address, but the DHCP client keeps its
  # lease until it renews, which can be an hour away. Holding the link down
  # while the session is gone stops the DHCP client and has VintageNet report
  # the interface as down; bringing it up starts the client for the new
  # session.
  defp release_link(%{session_dropped?: true} = state) do
    set_link(state.ifname, "up")
    %{state | session_dropped?: false}
  end

  defp release_link(state), do: state

  defp set_link(ifname, up_or_down) do
    _ = System.cmd("ip", ["link", "set", ifname, up_or_down])
    :ok
  end

  defp validate_iccid(iccid) when is_binary(iccid), do: :ok
  defp validate_iccid(_iccid), do: {:error, :invalid_iccid}

  # On LTE the network attach already opens the default bearer, with the APN
  # of the modem's attach profile. When that APN is not the provider's (e.g.
  # the factory default of another carrier), the data session cannot start
  # until the profile is fixed and the modem attaches again.
  defp prepare_3gpp_profile(provider, state) do
    case WirelessData.get_lte_attach_pdn_list(state.qmi) do
      {:ok, [attach_profile_index | _]} ->
        with :ok <- set_attach_apn(attach_profile_index, provider.apn, state) do
          {:ok, attach_profile_index}
        end

      _no_attach_profile ->
        {:ok, @default_3gpp_profile_index}
    end
  end

  defp set_attach_apn(profile_index, apn, state) do
    case WirelessData.get_profile_settings(state.qmi, profile_index) do
      {:ok, %{apn: ^apn}} -> :ok
      _other -> replace_attach_apn(profile_index, apn, state)
    end
  end

  defp replace_attach_apn(profile_index, apn, state) do
    Logger.info(
      "[VintageNetQMI] Setting the APN of LTE attach profile #{profile_index} to #{inspect(apn)} and attaching again"
    )

    with {:ok, %{extended_error_code: nil}} <-
           WirelessData.modify_profile_settings(state.qmi, profile_index,
             apn: apn,
             auth_method: :none,
             username: "",
             password: ""
           ),
         :ok <- DeviceManagement.set_operating_mode(state.qmi, :low_power) do
      DeviceManagement.set_operating_mode(state.qmi, :online)
    else
      {:ok, has_error} -> {:error, has_error}
      error -> error
    end
  end

  defp bam_dmux_channel(ifname) do
    with {:ok, driver} <- File.read_link("/sys/class/net/#{ifname}/device/driver"),
         "bam-dmux" <- Path.basename(driver),
         {:ok, dev_port} <- File.read("/sys/class/net/#{ifname}/dev_port") do
      {:ok, dev_port |> String.trim() |> String.to_integer()}
    else
      _not_bam_dmux -> :error
    end
  end

  defp set_roaming_allowed_for_provider(
         %{roaming_allowed?: roaming_allowed?},
         profile_index,
         state
       ) do
    case WirelessData.modify_profile_settings(state.qmi, profile_index,
           # We have to set the opposite of what was passed in because QMI
           # configures if roaming is disallowed whereas our public
           # configuration API configures if roaming is allowed.
           roaming_disallowed: !roaming_allowed?
         ) do
      {:ok, %{extended_error_code: nil}} ->
        :ok

      {:ok, has_error} ->
        {:error, has_error}

      error ->
        error
    end
  end

  defp set_roaming_allowed_for_provider(_, _, _) do
    :ok
  end

  defp maybe_start_try_to_connect_timer(%{iccid: nil} = state), do: state

  defp maybe_start_try_to_connect_timer(state) do
    if Configuration.required_configured?(state.configuration) do
      start_try_to_connect_timer(state)
    else
      state
    end
  end

  defp start_try_to_connect_timer(state) do
    _ = Process.send_after(self(), :try_to_connect, state.connect_retry_interval)
    state
  end
end
