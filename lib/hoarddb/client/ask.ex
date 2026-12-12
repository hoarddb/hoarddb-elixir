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

defmodule Hoarddb.Client.Ask do
  @moduledoc false

  alias Hoarddb.Client.Error
  alias Hoarddb.Link
  alias Hoarddb.Wire.ErrorFrame
  alias Hoarddb.Wire.Frame

  @reply_opcode 223
  @error_opcode 0xA2

  # One frame to the member the client is connected to, for the two requests any
  # node can answer (list and count): there is no owner to route to and nothing to
  # resend, so a failure is the answer.
  def run(client, opcode, payload, options) do
    settings = GenServer.call(client, :settings)
    request_id = Keyword.get(options, :request_id) || :crypto.strong_rand_bytes(16)
    timeout = Keyword.get(options, :timeout, settings.request_timeout)

    with {:ok, link} <- link(client),
         bytes = Frame.encode(Frame.new(opcode, request_id, payload)),
         {:ok, frame} <- call(link, bytes, timeout) do
      answer(frame, request_id)
    end
  end

  defp link(client) do
    case GenServer.call(client, :admin_link, :infinity) do
      {:ok, _address, link} -> {:ok, link}
      {:error, %Error{} = error} -> {:error, error}
      {:error, _other} -> {:error, no_node()}
    end
  end

  defp call(link, bytes, timeout) do
    case Link.call(link, bytes, timeout) do
      {:ok, frame} -> {:ok, frame}
      {:error, %Link.Error{} = error} -> {:error, Error.from_link(error)}
    end
  end

  defp answer(%Frame{opcode: @reply_opcode, payload: payload}, _request_id), do: {:ok, payload}

  defp answer(%Frame{opcode: @error_opcode, payload: payload}, request_id) do
    frame = ErrorFrame.decode(payload)

    {:error,
     Error.new(:refused, ErrorFrame.message(frame),
       code_name: ErrorFrame.code_name(frame),
       detail: ErrorFrame.detail(frame),
       write_outcome: ErrorFrame.write_outcome(frame),
       request_id: Base.encode16(request_id, case: :lower)
     )}
  end

  defp answer(%Frame{opcode: opcode}, request_id) do
    {:error,
     Error.new(
       :bad_reply,
       "The node answered request #{Base.encode16(request_id, case: :lower)} with opcode " <>
         "#{opcode}, which is not a ring reply. Fix: check that the node and the driver speak " <>
         "the same protocol version.",
       request_id: Base.encode16(request_id, case: :lower)
     )}
  end

  defp no_node do
    Error.new(
      :no_node,
      "No node of the cluster could be reached. Fix: check that the servers are running and " <>
        "that this host can reach the addresses they publish."
    )
  end
end
