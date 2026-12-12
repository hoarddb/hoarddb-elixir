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

defmodule Hoarddb.Client.Request.Context do
  @moduledoc """
  What a request builder is given: the bucket's header, and the epoch and state
  sequence of the client's topology (0 and 0 when it has none, which asks the
  node to route).
  """

  @enforce_keys [:header, :epoch, :state_seq]
  defstruct [:header, :epoch, :state_seq]

  @type t :: %__MODULE__{
          header: Hoarddb.Client.BucketHeader.t(),
          epoch: non_neg_integer(),
          state_seq: non_neg_integer()
        }
end

defmodule Hoarddb.Client.Request do
  @moduledoc false

  alias Hoarddb.Bson.Reader
  alias Hoarddb.Client.BucketHeader
  alias Hoarddb.Client.Error
  alias Hoarddb.Client.Request.Context
  alias Hoarddb.Client.Retry
  alias Hoarddb.Link
  alias Hoarddb.Ring.Slot
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Canonical.Admin
  alias Hoarddb.Wire.ErrorFrame
  alias Hoarddb.Wire.Frame

  @keyed_opcode 220
  @admin_opcode 221
  @reply_opcode 223
  @error_opcode 0xA2

  # A refusal that says the client's view is behind is followed by a fresh view and
  # a resend this many times; after that the refusal is the answer.
  @max_moves 3

  @moved_codes ["NOT_OWNER", "STALE_EPOCH", "OWNER_DOWN"]

  defstruct [
    :client,
    :database,
    :bucket,
    :encoded_id,
    :builder,
    :request_id,
    :timeout,
    :clock,
    :began,
    epoch: 0,
    new_header: false,
    schema_refusals: 0,
    moves: 0,
    relearned: false,
    write: false,
    avoid: [],
    redialed: false,
    lost: nil,
    lost_why: nil,
    passing: 0,
    trail: nil
  ]

  @doc false
  def run(client, database, bucket, encoded_id, builder, options) do
    case start(client, database, bucket, encoded_id, builder, options) do
      {:error, %Error{} = error} -> {:error, locate(error, database, bucket)}
      other -> other
    end
  end

  # Every error of a keyed call names the bucket it was about.
  defp locate(%Error{database: nil, bucket: nil} = error, database, bucket),
    do: %{error | database: database, bucket: bucket}

  defp locate(error, _database, _bucket), do: error

  defp start(client, database, bucket, encoded_id, builder, options) do
    settings = GenServer.call(client, :settings)
    request_id = Keyword.get(options, :request_id) || :crypto.strong_rand_bytes(16)

    if byte_size(request_id) == 16 do
      call = %__MODULE__{
        client: client,
        database: database,
        bucket: bucket,
        encoded_id: encoded_id,
        builder: builder,
        request_id: request_id,
        timeout: Keyword.get(options, :timeout, settings.request_timeout),
        clock: settings.clock,
        began: settings.clock.now.()
      }

      attempt(call)
    else
      {:error,
       Error.new(
         :bad_option,
         "Option request_id: must be 16 bytes. Fix: pass the id of the earlier call, or leave it out."
       )}
    end
  end

  defp attempt(%__MODULE__{} = call) do
    with {:ok, header} <- header(call, call.new_header),
         call = %{call | new_header: false},
         {epoch, state_seq} = GenServer.call(call.client, :view, :infinity),
         call = %{call | epoch: epoch},
         {:ok, built} <- build(call, header, state_seq) do
      deliver(%{call | write: built.write}, built)
    else
      {:undeclared, message} -> undeclared(call, message)
      {:error, _error} = error -> error
    end
  end

  defp deliver(call, built) do
    case route(call) do
      {:ok, %{address: address}} when call.lost != nil and address != call.lost ->
        # A write that may have been applied goes to the member it was sent to
        # and to no other copy: only the owner's dedupe can settle it.
        {:error, unknown(call, call.lost_why)}

      {:ok, route} ->
        call |> send_request(route, built) |> settle(call)

      {:error, error} ->
        no_route(call, error)
    end
  end

  defp no_route(%__MODULE__{lost: lost} = call, _error) when lost != nil do
    {:error, unknown(call, call.lost_why)}
  end

  # Every copy a read was lost on is asked once more: the connection that ended
  # may have been the only thing wrong with it.
  defp no_route(%__MODULE__{avoid: [_ | _], redialed: false} = call, _error) do
    attempt(%{call | avoid: [], redialed: true})
  end

  defp no_route(%__MODULE__{} = call, error), do: {:error, no_node(call, error)}

  # An alter by another client may have added the field since the header was read:
  # look once more before believing the name is wrong.
  defp undeclared(%__MODULE__{relearned: false} = call, _message) do
    attempt(%{call | relearned: true, new_header: true})
  end

  defp undeclared(%__MODULE__{} = call, message) do
    {:error, Error.new(:refused, message, code_name: "FIELD_TYPE", request_id: hex(call))}
  end

  defp settle({:refusal, %ErrorFrame{} = frame}, call) do
    code_name = ErrorFrame.code_name(frame)

    cond do
      Retry.retries?(ErrorFrame.code(frame)) -> pass_by_itself(call, frame)
      code_name == "SCHEMA_NOT_CURRENT" -> schema_not_current(call, frame)
      code_name in @moved_codes and call.moves < @max_moves -> moved(call)
      true -> {:error, refusal(call, frame)}
    end
  end

  # The answer never came, or the connection ended with the request in flight.
  defp settle({:lost, address, why}, %__MODULE__{write: true, lost: nil} = call) do
    attempt(%{call | lost: address, lost_why: why, trail: worse(call.trail, "unknown")})
  end

  defp settle({:lost, _address, why}, %__MODULE__{write: true} = call),
    do: {:error, unknown(call, why)}

  defp settle({:lost, address, _why}, %__MODULE__{} = call) do
    attempt(%{call | avoid: [address | call.avoid]})
  end

  defp settle({:timed_out, why}, %__MODULE__{write: true} = call),
    do: {:error, unknown(call, why)}

  defp settle({:timed_out, why}, %__MODULE__{} = call) do
    {:error, Error.new(:timeout, why, request_id: hex(call))}
  end

  defp settle(result, _call), do: result

  # NO_QUORUM, LEASE_LAPSED, DECL_UNAVAILABLE, UNAVAILABLE and STOPPING are sent
  # again under the same id after a growing wait, until the request timeout.
  defp pass_by_itself(%__MODULE__{} = call, %ErrorFrame{} = frame) do
    passing = call.passing + 1

    call = %{
      call
      | passing: passing,
        schema_refusals: 0,
        trail: worse_for(call, ErrorFrame.write_outcome(frame))
    }

    remaining = call.timeout - (call.clock.now.() - call.began)
    wait = Retry.delay(passing, call.clock)

    if wait < remaining do
      :ok = call.clock.sleep.(wait)
      attempt(call)
    else
      if remaining > 0, do: :ok = call.clock.sleep.(remaining)
      {:error, gave_up(call, frame, passing)}
    end
  end

  defp gave_up(call, frame, sends) do
    why =
      "#{call.database}.#{call.bucket} was still refused with #{ErrorFrame.code_name(frame)} after " <>
        "#{call.timeout} ms and #{sends} sends under request id #{hex(call)}: #{ErrorFrame.message(frame)}."

    if call.write and call.trail != "not_applied" do
      unknown(call, why)
    else
      Error.new(
        :timeout,
        why <>
          " The cluster has not settled. Fix: check that a majority of the nodes are running, then repeat " <>
          "the call with request_id: Base.decode16!(\"#{hex(call)}\", case: :lower), or raise request_timeout:.",
        code_name: ErrorFrame.code_name(frame),
        write_outcome: if(call.write, do: call.trail),
        request_id: hex(call)
      )
    end
  end

  defp unknown(call, why) do
    Error.new(
      :unknown_outcome,
      "#{why} The write was sent, so the server may or may not have applied it (request id #{hex(call)}). " <>
        "Fix: to retry it safely send it again under the same request id #{hex(call)}, by passing " <>
        "request_id: Base.decode16!(\"#{hex(call)}\", case: :lower).",
      write_outcome: "unknown",
      request_id: hex(call)
    )
  end

  # The least certain word seen across the attempts of one request id: unknown over
  # applied over not_applied, and a refusal that says nothing counts as unknown.
  defp worse_for(%__MODULE__{write: true, trail: trail}, word),
    do: worse(trail, word || "unknown")

  defp worse_for(%__MODULE__{trail: trail}, _word), do: trail

  defp worse(nil, word), do: word
  defp worse(trail, word), do: Enum.max_by([trail, word], &rank/1)

  defp rank("not_applied"), do: 0
  defp rank("applied"), do: 1
  defp rank(_unknown), do: 2

  defp schema_not_current(%__MODULE__{schema_refusals: 0} = call, _frame) do
    attempt(%{call | schema_refusals: 1, new_header: true})
  end

  defp schema_not_current(%__MODULE__{} = call, frame) do
    {:error,
     Error.new(
       :schema_not_current,
       "#{call.database}.#{call.bucket} was refused twice with SCHEMA_NOT_CURRENT, the second time after " <>
         "its header was read again: #{ErrorFrame.message(frame)}. Nothing was written. Fix: run " <>
         "'describe bucket #{call.bucket} in #{call.database}' to see the declaration in force, finish an " <>
         "interrupted alter of the bucket by running it again, then repeat the call with request id #{hex(call)}.",
       code_name: "SCHEMA_NOT_CURRENT",
       write_outcome: "not_applied",
       request_id: hex(call)
     )}
  end

  defp moved(%__MODULE__{} = call) do
    :ok = GenServer.call(call.client, {:refresh, call.epoch}, :infinity)
    attempt(%{call | moves: call.moves + 1})
  end

  defp build(call, header, state_seq) do
    case call.builder.(%Context{header: header, epoch: call.epoch, state_seq: state_seq}) do
      {:ok, %{write: write, payload: payload}} when is_boolean(write) and is_binary(payload) ->
        {:ok, %{write: write, payload: payload}}

      {:undeclared, message} when is_binary(message) ->
        {:undeclared, message}

      {:error, %Error{}} = error ->
        error

      other ->
        {:error,
         Error.new(
           :bad_option,
           "The request builder returned #{inspect(other)}. Fix: return {:ok, %{write: boolean, payload: binary}}, " <>
             "or {:undeclared, message} for a field the bucket does not declare."
         )}
    end
  end

  # :infinity because the client dials inside this call; each dial is bounded by the
  # dial and request timeouts, and a 5 s default would end the caller with an exit
  # while a dead member is still being tried.
  defp route(call) do
    slot = Slot.of(call.database, call.bucket, call.encoded_id)

    case GenServer.call(call.client, {:route, call.database, slot, call.avoid}, :infinity) do
      {:ok, route} -> {:ok, route}
      {:error, error} -> {:error, no_node(call, error)}
    end
  end

  defp no_node(_call, %Error{} = error), do: error

  defp no_node(call, _none) do
    Error.new(
      :no_node,
      "No node of the cluster could be reached for #{call.database}.#{call.bucket}. Fix: check that " <>
        "the servers are running and that this host can reach the addresses they publish."
    )
  end

  defp send_request(call, %{link: link, address: address}, %{payload: payload}) do
    bytes = Frame.encode(Frame.new(@keyed_opcode, call.request_id, payload))

    case Link.call(link, bytes, remaining(call)) do
      {:ok, %Frame{opcode: @reply_opcode, payload: reply}} ->
        {:ok, reply}

      {:ok, %Frame{opcode: @error_opcode, payload: error}} ->
        {:refusal, ErrorFrame.decode(error)}

      {:ok, %Frame{opcode: opcode}} ->
        {:error, unexpected(call, opcode)}

      {:error, %Link.Error{kind: :connection_ended, message: why}} ->
        :ok = GenServer.call(call.client, {:ended, address, link})
        {:lost, address, why}

      {:error, %Link.Error{kind: :timeout, message: why}} ->
        {:timed_out, why}

      {:error, %Link.Error{} = error} ->
        {:error, Error.from_link(error)}
    end
  end

  defp remaining(call), do: max(call.timeout - (call.clock.now.() - call.began), 1)

  defp refusal(call, %ErrorFrame{} = frame) do
    Error.new(:refused, ErrorFrame.message(frame),
      code_name: ErrorFrame.code_name(frame),
      detail: ErrorFrame.detail(frame),
      write_outcome: ErrorFrame.write_outcome(frame),
      request_id: hex(call)
    )
  end

  defp hex(call), do: Base.encode16(call.request_id, case: :lower)

  defp unexpected(call, opcode) do
    Error.new(
      :bad_reply,
      "The node answered request #{hex(call)} with opcode #{opcode}, which is " <>
        "not a ring reply. Fix: check that the node and the driver speak the same protocol version."
    )
  end

  ## header

  defp header(call, force?) do
    key = {call.database, call.bucket}

    case {force?, GenServer.call(call.client, {:cached_header, key})} do
      {false, {:ok, %BucketHeader{} = header}} -> {:ok, header}
      _ -> describe(call, key)
    end
  end

  defp describe(call, key), do: describe(call, key, 1)

  defp describe(call, key, failures) do
    body =
      Canonical.encode_admin(%Admin{
        cmd: "describe_bucket",
        database: call.database,
        bucket: call.bucket
      })

    with {:ok, _address, link} <- admin_link(call),
         bytes = Frame.encode(Frame.new(@admin_opcode, :crypto.strong_rand_bytes(16), body)),
         {:ok, frame} <- link_call(link, bytes, call) do
      read_header(call, key, frame, failures)
    end
  end

  defp admin_link(call) do
    case GenServer.call(call.client, :admin_link, :infinity) do
      {:ok, address, link} -> {:ok, address, link}
      {:error, error} -> {:error, no_node(call, error)}
    end
  end

  defp link_call(link, bytes, call) do
    case Link.call(link, bytes, remaining(call)) do
      {:ok, frame} -> {:ok, frame}
      {:error, %Link.Error{} = error} -> {:error, Error.from_link(error)}
    end
  end

  defp read_header(call, key, %Frame{opcode: @error_opcode, payload: payload}, failures) do
    frame = ErrorFrame.decode(payload)
    remaining = call.timeout - (call.clock.now.() - call.began)
    wait = Retry.delay(failures, call.clock)

    if Retry.retries?(ErrorFrame.code(frame)) and wait < remaining do
      :ok = call.clock.sleep.(wait)
      describe(call, key, failures + 1)
    else
      {:error, refusal(call, frame)}
    end
  end

  defp read_header(call, key, %Frame{opcode: @reply_opcode, payload: payload}, _failures) do
    with {:ok, header} <-
           BucketHeader.from_document(call.database, call.bucket, Reader.read(payload)) do
      :ok = GenServer.call(call.client, {:put_header, key, header})
      {:ok, header}
    else
      {:error, why} when is_binary(why) ->
        {:error,
         Error.new(
           :bad_reply,
           "The node's description of #{call.database}.#{call.bucket} is not a describe_bucket reply (#{why}). " <>
             "Fix: check that the node and the driver speak the same protocol version."
         )}
    end
  end

  defp read_header(call, _key, %Frame{opcode: opcode}, _failures),
    do: {:error, unexpected(call, opcode)}
end
