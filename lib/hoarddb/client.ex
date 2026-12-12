# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Boeger IT Sh.p.k
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule Hoarddb.Client do
  @moduledoc """
  A connection pool and router for one hoardDB ring: it learns the cluster from
  a seed node, keeps one `Hoarddb.Link` per member (dialled when a key first
  needs the member), and sends each keyed request to the member that owns the
  key's slot.

      {:ok, client} =
        Hoarddb.Client.start_link(
          seeds: ["localhost:7433"],
          user: "ada",
          password: "secret",
          fingerprint: "SHA256:..."
        )

      {:ok, reply_payload} =
        Hoarddb.Client.request(client, {"app", "User"}, encoded_id, fn context ->
          {:ok, %{write: false, payload: keyed_request_bytes(context)}}
        end)

  `request/5` is the one function the document and store verbs are built on:
  they build the keyed payload from the bucket's header and this module routes,
  refreshes and resends it.

  ## Options

    * `:seeds` - the addresses (`host:port`) to learn the cluster from; the
      first that answers is the seed. `:address` names a single seed.
    * `:user`, `:password` - the account.
    * `:fingerprint`, `:fingerprints`, `:known_servers`, `:insecure` - the trust
      options of `Hoarddb.Link`; one of them is required.
    * `:dial_timeout` - milliseconds for one TCP and TLS connect (default 5000;
      a member other than the seed is given at most 5000).
    * `:request_timeout` - milliseconds a call may spend, refusals and waits
      included (default 30000).
    * `:eager_dial` - `true` to connect to a seed and log in before `start_link/1`
      returns, so a wrong address, key or password fails there and not on the
      first call (default `false`: nothing is dialled until a call needs it).
    * `:clock` - a `Hoarddb.Client.Clock` (default the system clock); tests pass
      their own so nothing sleeps.
    * `:name` - registers the client process.
  """

  use GenServer

  alias Hoarddb.Client.BucketHeader
  alias Hoarddb.Client.Clock
  alias Hoarddb.Client.Error
  alias Hoarddb.Client.Request
  alias Hoarddb.Client.Topology
  alias Hoarddb.Link
  alias Hoarddb.Link.Credential
  alias Hoarddb.Trust.Policy
  alias Hoarddb.Wire.Frame

  @topology_opcode 222
  @reply_opcode 223
  @member_dial_timeout 5_000
  @view_retry_ms 1_000
  @dial_hold_ms 1_000
  @trust_hold_ms 30_000
  @link_options [
    :user,
    :password,
    :fingerprint,
    :fingerprints,
    :known_servers,
    :insecure,
    :derived,
    :dial_timeout,
    :request_timeout
  ]

  defmodule State do
    @moduledoc false
    @enforce_keys [:options, :seeds, :clock, :request_timeout, :credential]
    defstruct [
      :options,
      :credential,
      :seeds,
      :clock,
      :request_timeout,
      topology: nil,
      view_retry_at: nil,
      links: %{},
      holds: %{},
      headers: %{}
    ]
  end

  @doc """
  Starts the client. Nothing is dialled yet unless `eager_dial: true` is given; a
  missing or mixed option fails here, with the option and the fix named. With
  `eager_dial: true` a seed that cannot be reached, or that refuses the key or the
  login, is returned here as the error.
  """
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, Error.t()}
  def start_link(options) when is_list(options) do
    with {:ok, seeds} <- seeds(options),
         :ok <- text_option(options, :user),
         :ok <- text_option(options, :password),
         :ok <- eager_option(options),
         {:ok, _policy} <- trust(hd(seeds), options) do
      state = %State{
        options: options,
        seeds: seeds,
        credential: Credential.new(Keyword.fetch!(options, :user)),
        clock: Keyword.get(options, :clock, Clock.real()),
        request_timeout: Keyword.get(options, :request_timeout, 30_000)
      }

      genserver_options = Keyword.take(options, [:name])

      with {:ok, client} <- GenServer.start_link(__MODULE__, state, genserver_options) do
        if Keyword.get(options, :eager_dial, false), do: dial_now(client), else: {:ok, client}
      end
    end
  end

  defp dial_now(client) do
    case GenServer.call(client, :eager_dial, :infinity) do
      :ok ->
        {:ok, client}

      {:error, %Error{} = error} ->
        GenServer.stop(client, :normal)
        {:error, error}
    end
  end

  defp eager_option(options) do
    case Keyword.get(options, :eager_dial, false) do
      flag when is_boolean(flag) ->
        :ok

      _other ->
        bad_option(
          "Option eager_dial: is true or false. Fix: pass eager_dial: true, or leave it out."
        )
    end
  end

  @doc """
  Sends one keyed request to the member that owns the key and returns the reply
  payload.

  `bucket_ref` is `{database, bucket}` and `encoded_id` the encoded document id
  the slot is made from. `builder` receives a `Hoarddb.Client.Request.Context`
  (the bucket's header and the epoch and state sequence of the client's
  topology) and returns `{:ok, %{write: boolean, payload: binary}}`. A resend
  calls it again, so it must be a pure function of the context.

  Options: `:request_id` (16 bytes, to send an earlier call again under the same
  id) and `:timeout` (milliseconds for this call).
  """
  @spec request(
          GenServer.server(),
          {String.t(), String.t()},
          binary(),
          (term() -> term()),
          keyword()
        ) ::
          {:ok, binary()} | {:error, Error.t()}
  def request(client, {database, bucket}, encoded_id, builder, options \\ [])
      when is_binary(database) and is_binary(bucket) and is_binary(encoded_id) and
             is_function(builder, 1) do
    Request.run(client, database, bucket, encoded_id, builder, options)
  end

  @doc """
  Sends one frame to the node the client is connected to and returns the reply
  payload. It is for the requests any node can answer, a list or a count, which
  have no owner to route to; a failure is returned and nothing is resent.

  Options: `:request_id` (16 bytes) and `:timeout` (milliseconds).

  ```elixir
  {:ok, payload} = Hoarddb.Client.ask(client, 219, count_request_bytes)
  ```
  """
  @spec ask(GenServer.server(), non_neg_integer(), binary(), keyword()) ::
          {:ok, binary()} | {:error, Error.t()}
  def ask(client, opcode, payload, options \\ [])
      when is_integer(opcode) and is_binary(payload) and is_list(options) do
    Hoarddb.Client.Ask.run(client, opcode, payload, options)
  end

  @doc "How many connections are open right now."
  @spec open_connections(GenServer.server()) :: non_neg_integer()
  def open_connections(client), do: GenServer.call(client, :open_connections)

  @doc "Closes every connection and stops the client."
  @spec close(GenServer.server()) :: :ok
  def close(client), do: GenServer.stop(client, :normal)

  ## options

  defp seeds(options) do
    case Keyword.get(options, :seeds) || List.wrap(Keyword.get(options, :address)) do
      [_ | _] = seeds ->
        if Enum.all?(seeds, &(is_binary(&1) and &1 != "")) do
          {:ok, seeds}
        else
          bad_option(
            "Option seeds: holds an entry that is not an address. Fix: pass seeds: [\"host:7433\"]."
          )
        end

      _none ->
        bad_option(
          "Option seeds: is required. Fix: pass seeds: [\"host:7433\"], the address of any node."
        )
    end
  end

  defp text_option(options, key) do
    case Keyword.get(options, key) do
      value when is_binary(value) and value != "" -> :ok
      _missing -> bad_option("Option #{key}: is required. Fix: pass #{key}: \"...\".")
    end
  end

  defp trust(address, options) do
    case Policy.from_options(address, options) do
      {:ok, policy} -> {:ok, policy}
      {:error, %Link.Error{} = error} -> {:error, Error.from_link(error)}
    end
  end

  defp bad_option(message), do: {:error, Error.new(:bad_option, message)}

  ## server

  @impl GenServer
  def init(%State{} = state) do
    # A link that ends sends an exit message instead of taking the client with it.
    Process.flag(:trap_exit, true)
    {:ok, state}
  end

  @impl GenServer
  def handle_info({:EXIT, pid, _reason}, %State{links: links} = state) do
    {:noreply, %{state | links: Map.reject(links, fn {_address, link} -> link == pid end)}}
  end

  def handle_info(_message, %State{} = state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:settings, _from, %State{} = state) do
    {:reply, %{clock: state.clock, request_timeout: state.request_timeout}, state}
  end

  def handle_call(:eager_dial, _from, %State{} = state) do
    case pick(state, state.seeds, MapSet.new()) do
      {:ok, _address, _link, state} -> {:reply, :ok, state}
      {:error, error, state} -> {:reply, {:error, error}, state}
    end
  end

  def handle_call(:open_connections, _from, %State{links: links} = state) do
    {:reply, map_size(links), state}
  end

  def handle_call(:view, _from, %State{} = state) do
    state = ensure_topology(state)
    {:reply, view(state), state}
  end

  def handle_call({:refresh, seen_epoch}, _from, %State{} = state) do
    # A view newer than the one the caller used was fetched by another call.
    state =
      case state.topology do
        %Topology{epoch: epoch} when epoch > seen_epoch -> state
        _older -> fetch_topology(state)
      end

    {:reply, :ok, state}
  end

  # A caller saw the link end before this process was told: forget it now, so the
  # next route dials again instead of finding a link that is about to be gone.
  def handle_call({:ended, address, link}, _from, %State{links: links} = state) do
    close_link(link)
    links = if Map.get(links, address) == link, do: Map.delete(links, address), else: links
    {:reply, :ok, %{state | links: links}}
  end

  def handle_call({:cached_header, key}, _from, %State{headers: headers} = state) do
    {:reply, Map.fetch(headers, key), state}
  end

  def handle_call({:put_header, key, %BucketHeader{} = header}, _from, %State{} = state) do
    {:reply, :ok, %{state | headers: Map.put(state.headers, key, header)}}
  end

  def handle_call(:admin_link, _from, %State{} = state) do
    state = ensure_topology(state)

    case pick(state, state.seeds ++ member_addresses(state), MapSet.new()) do
      {:ok, address, link, state} -> {:reply, {:ok, address, link}, state}
      {:error, error, state} -> {:reply, {:error, error}, state}
    end
  end

  def handle_call({:route, database, slot, avoid}, _from, %State{} = state) do
    state = ensure_topology(state)
    {epoch, state_seq} = view(state)

    case pick(state, candidates(state, database, slot), MapSet.new(avoid)) do
      {:ok, address, link, state} ->
        {:reply, {:ok, %{address: address, link: link, epoch: epoch, state_seq: state_seq}},
         state}

      {:error, error, state} ->
        {:reply, {:error, error}, state}
    end
  end

  @impl GenServer
  def terminate(_reason, %State{links: links}) do
    Enum.each(links, fn {_address, link} -> close_link(link) end)
  end

  # A link that ended on its own is already gone; closing it is not an error.
  defp close_link(link) do
    Link.close(link)
  catch
    :exit, _already_gone -> :ok
  end

  ## topology

  defp view(%State{topology: nil}), do: {0, 0}

  defp view(%State{topology: %Topology{epoch: epoch, state_seq: state_seq}}),
    do: {epoch, state_seq}

  # The topology is fetched once, from the first seed that answers. A failed
  # fetch leaves the client without a view for a second and sends every request to
  # a seed meanwhile.
  defp ensure_topology(%State{topology: %Topology{}} = state), do: state

  defp ensure_topology(%State{clock: clock, view_retry_at: retry_at} = state) do
    if retry_at != nil and clock.now.() < retry_at, do: state, else: fetch_topology(state)
  end

  defp fetch_topology(%State{} = state) do
    case pick(state, state.seeds, MapSet.new()) do
      {:ok, _address, link, state} ->
        frame =
          Frame.new(
            @topology_opcode,
            :crypto.strong_rand_bytes(16),
            Topology.whole_view_request()
          )

        with {:ok, %Frame{opcode: @reply_opcode, payload: payload}} <-
               Link.call(link, Frame.encode(frame), state.request_timeout),
             {:ok, topology} <- Topology.decode(payload) do
          %{state | topology: topology}
        else
          _failed -> wait_to_fetch(state)
        end

      {:error, _error, state} ->
        wait_to_fetch(state)
    end
  end

  defp wait_to_fetch(%State{clock: clock} = state),
    do: %{state | view_retry_at: clock.now.() + @view_retry_ms}

  # The addresses to try for a slot, best first: the copies of the slot that are
  # not down, then the seeds, then every other member by id. A member the
  # topology gives no address is skipped.
  defp candidates(%State{topology: nil, seeds: seeds}, _database, _slot), do: seeds

  defp candidates(%State{topology: topology, seeds: seeds} = state, database, slot) do
    copies =
      topology
      |> Topology.copies(database, slot)
      |> Enum.reject(&(&1.state == :down))
      |> Enum.map(& &1.id)
      |> Enum.flat_map(&member_address(topology, &1))

    Enum.uniq(copies ++ seeds ++ member_addresses(state))
  end

  defp member_addresses(%State{topology: nil}), do: []

  defp member_addresses(%State{topology: topology}) do
    topology.members
    |> Enum.reject(&(&1.state == :down))
    |> Enum.flat_map(&member_address(topology, &1.id))
  end

  defp member_address(%Topology{addresses: addresses}, id) do
    case Map.get(addresses, id) do
      address when is_binary(address) and address != "" -> [address]
      _none -> []
    end
  end

  ## links

  # The first candidate that is not avoided or held and can be dialled. A dial
  # that fails holds the address, so a dead node costs one failed dial a second
  # and not one per call.
  defp pick(%State{} = state, candidates, avoid) do
    pick(state, candidates, avoid, nil)
  end

  defp pick(%State{} = state, [], _avoid, last_error) do
    {:error, last_error || :no_candidate, state}
  end

  defp pick(%State{clock: clock, holds: holds} = state, [address | rest], avoid, last_error) do
    cond do
      MapSet.member?(avoid, address) ->
        pick(state, rest, avoid, last_error)

      held_error = held(holds, address, clock) ->
        # The refusal that held the address is the answer, not "no node": a wrong
        # key or password must reach the caller as itself.
        pick(state, rest, avoid, last_error || held_error)

      true ->
        case ensure_link(state, address) do
          {:ok, link, state} -> {:ok, address, link, state}
          {:error, error, state} -> pick(state, rest, avoid, error)
        end
    end
  end

  # The error that holds `address` while the hold lasts, else nil. No entry means
  # not held: a default time of 0 would read as held whenever the monotonic clock is
  # below zero, which the system clock may be.
  defp held(holds, address, clock) do
    case Map.fetch(holds, address) do
      {:ok, {until, error}} -> if until > clock.now.(), do: error
      :error -> nil
    end
  end

  defp ensure_link(%State{links: links} = state, address) do
    case Map.fetch(links, address) do
      {:ok, link} ->
        if Process.alive?(link), do: {:ok, link, state}, else: dial(state, address)

      :error ->
        dial(state, address)
    end
  end

  defp dial(%State{credential: credential} = state, address) do
    case Credential.ended(credential) do
      nil -> dial_open(state, address)
      %Link.Error{} = ended -> {:error, Error.from_link(ended), state}
    end
  end

  defp dial_open(%State{options: options, clock: clock, credential: credential} = state, address) do
    seed? = address in state.seeds
    dial_timeout = Keyword.get(options, :dial_timeout, 5_000)
    dial_timeout = if seed?, do: dial_timeout, else: min(dial_timeout, @member_dial_timeout)

    link_options =
      options
      |> Keyword.take(@link_options)
      |> Keyword.put(:dial_timeout, dial_timeout)
      |> Keyword.put(:address, address)
      |> Keyword.put(:derived, Credential.derived(credential))

    case Link.start_link(link_options) do
      {:ok, link} ->
        state = keep_login(state, link)
        {:ok, link, %{state | links: Map.put(state.links, address, link)}}

      {:error, %Link.Error{kind: :salt_mismatch, offer: offer}} ->
        {error, credential} = Credential.foreign(credential, offer, address, clock.now.())
        hold_address(%{state | credential: credential}, address, error, @dial_hold_ms)

      {:error, %Link.Error{kind: kind} = error} ->
        hold = if kind in [:connection_failed, :timeout], do: @dial_hold_ms, else: @trust_hold_ms
        hold_address(state, address, error, hold)
    end
  end

  # The first successful login keeps its keys and lets the password go: every later
  # connection answers from the keys. A login on kept keys drops a lagging-node
  # sighting. The keys are kept only once a login succeeded, so a refused password
  # is never remembered as a derivation.
  defp keep_login(%State{credential: credential, options: options} = state, link) do
    case Credential.derived(credential) do
      nil ->
        credential = Credential.keep(credential, Link.derived(link))
        %{state | credential: credential, options: Keyword.delete(options, :password)}

      _kept ->
        %{state | credential: Credential.accepted(credential)}
    end
  end

  defp hold_address(
         %State{clock: clock, holds: holds} = state,
         address,
         %Link.Error{} = error,
         for_ms
       ) do
    client_error = Error.from_link(error)
    holds = Map.put(holds, address, {clock.now.() + for_ms, client_error})
    {:error, client_error, %{state | holds: holds}}
  end
end
