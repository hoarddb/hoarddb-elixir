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

defmodule Hoarddb.Client.Error do
  @moduledoc """
  Why a keyed request did not return a reply: the `kind` says which, and the
  message names what happened and the command or option that fixes it.

  Kinds:

    * `:refused` - the server answered with a refusal; `code_name`, `detail` and
      `write_outcome` carry what it said.
    * `:schema_not_current` - the bucket's declaration kept changing under the
      request, even after it was read again.
    * `:timeout` - a refusal that passes by itself did not pass within the
      request timeout, or no answer came for a read.
    * `:unknown_outcome` - a write was sent and no answer proves whether it was
      applied. Send it again under the same `request_id` to settle it.
    * `:no_node` - no member of the cluster could be reached.
    * `:bad_option`, `:bad_reply` - the call or the node's answer was malformed.
    * `:lagging_node` - a node challenged the login with an older copy of the
      account than this client logged in with; retry or use another node.
    * `:password_changed` - the account's password changed after this client
      logged in; make a new client with the new password.
    * a `Hoarddb.Link.Error` kind (`:no_trust`, `:pin_mismatch`, `:rejected`, ...)
      when a connection could not be made; `cause` holds that error.

  `request_id` is the hex of the id every send of the call used.
  """

  defexception [
    :kind,
    :message,
    :code_name,
    :request_id,
    :database,
    :bucket,
    :write_outcome,
    :detail,
    :cause
  ]

  @kinds [
    :refused,
    :schema_not_current,
    :timeout,
    :unknown_outcome,
    :no_node,
    :bad_option,
    :bad_reply
  ]

  @doc "The kinds this driver names itself; a connection failure carries a `Hoarddb.Link.Error` kind instead."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc """
  The message with what a person needs to act on it: the server's own text whole,
  then the code name, the request id and the `database.bucket` it was about.
  """
  @spec message(t()) :: String.t()
  def message(%__MODULE__{message: text} = error) do
    extras =
      [
        error.code_name && "code #{error.code_name}",
        error.request_id && "request id #{error.request_id}",
        error.database && error.bucket && "bucket #{error.database}.#{error.bucket}"
      ]
      |> Enum.filter(& &1)
      |> Enum.reject(&String.contains?(text, &1))

    if extras == [], do: text, else: text <> " (" <> Enum.join(extras, ", ") <> ")"
  end

  @type t :: %__MODULE__{
          kind: atom(),
          message: String.t(),
          code_name: String.t() | nil,
          request_id: String.t() | nil,
          database: String.t() | nil,
          bucket: String.t() | nil,
          write_outcome: String.t() | nil,
          detail: term(),
          cause: term()
        }

  @doc false
  @spec new(atom(), String.t(), keyword()) :: t()
  def new(kind, message, fields \\ []) do
    struct!(%__MODULE__{kind: kind, message: message}, fields)
  end

  @doc false
  @spec from_link(Hoarddb.Link.Error.t()) :: t()
  def from_link(%Hoarddb.Link.Error{kind: kind, message: message} = cause) do
    %__MODULE__{kind: kind, message: message, cause: cause}
  end
end
