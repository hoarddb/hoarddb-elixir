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
defmodule Hoarddb.Link.Error do
  @moduledoc """
  Why a connection could not be made, or ended: the `kind` says which, and the
  message names what happened and the fix.

  Kinds: `:bad_option`, `:no_trust`, `:pin_mismatch`, `:key_changed`,
  `:unknown_server`, `:unsupported_key`, `:trust_store`, `:connection_failed`,
  `:connection_ended`, `:timeout`, `:bad_request`, `:duplicate_request_id`,
  `:rejected`, `:lagging_node`, `:password_changed`, `:salt_mismatch`, `:challenge_refused`, `:server_proof_failed`, `:protocol_mismatch`,
  `:rate_limited`, `:server_unavailable`, `:exchange_broken`, `:unexpected_reply`.
  `fingerprint` is the key the server presented, when a trust refusal has one.

  `:lagging_node` is a node that may not have applied the account's latest change
  yet (retry, or use another node); `:password_changed` ends the client's login for
  good (make a new client with the new password); `:salt_mismatch` is the raw
  finding of one connection, which `Hoarddb.Client` turns into one of those two,
  and `offer` holds the `{salt, work_factors}` the node challenged with.
  """

  defexception [:kind, :message, :fingerprint, :offer]

  @type t :: %__MODULE__{
          kind: atom(),
          message: String.t(),
          fingerprint: String.t() | nil,
          offer: {binary(), Hoarddb.Auth.Scram.Parameters.t()} | nil
        }

  @doc false
  @spec new(atom(), String.t(), String.t() | nil) :: t()
  def new(kind, message, fingerprint \\ nil) do
    %__MODULE__{kind: kind, message: message, fingerprint: fingerprint}
  end
end
