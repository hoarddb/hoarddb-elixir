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

defmodule Hoarddb.Bucket.Codec do
  @moduledoc false

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.ProtocolError
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Client
  alias Hoarddb.Client.Error
  alias Hoarddb.Client.Request.Context
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Keyed
  alias Hoarddb.Wire.KeyedRead
  alias Hoarddb.Wire.Prologue
  alias Hoarddb.Wire.Reply
  alias Hoarddb.Wire.Uvarint

  @max_encoded_id Map.fetch!(Hoarddb.Wire.Constants.limits(), "MaxEncodedID")
  @string_tag 0x50

  ## ids

  # The ring's id encoding of a text id: a tag, the text with each zero byte
  # escaped, and a two-byte terminator. The typed value is the id as the insert
  # form carries it.
  def encode_id(id) when is_binary(id) do
    if String.valid?(id) do
      escaped = for <<byte <- id>>, into: <<>>, do: if(byte == 0, do: <<0, 0xFF>>, else: <<byte>>)
      encoded = <<@string_tag>> <> escaped <> <<0, 0>>

      if byte_size(encoded) > @max_encoded_id do
        {:error,
         bad_option(
           "The document id takes #{byte_size(encoded)} bytes encoded and a ring id takes at " <>
             "most #{@max_encoded_id} (each zero byte takes two). Fix: use a shorter id."
         )}
      else
        {:ok, {encoded, typed(Value.string(id))}}
      end
    else
      {:error,
       bad_option(
         "The document id is not valid UTF-8 text. Fix: send the id as well-formed text."
       )}
    end
  end

  def encode_id(other) do
    {:error,
     bad_option(
       "The document id must be text and #{inspect(other)} is not. Fix: pass the id as a string."
     )}
  end

  def decode_id(<<@string_tag, rest::binary>>) when byte_size(rest) >= 2 do
    rest |> binary_part(0, byte_size(rest) - 2) |> String.replace(<<0, 0xFF>>, <<0>>)
  end

  def decode_id(encoded), do: Base.encode16(encoded, case: :lower)

  ## values

  # The value as the wire carries it: its type byte, then its bytes. It is cut
  # from a document of one member so the one writer produces every byte.
  def typed(%Value{} = value) do
    wrapped = Writer.write(Document.new([{"v", value}]))
    <<_length::binary-size(4), type, "v", 0, rest::binary>> = wrapped
    <<type, binary_part(rest, 0, byte_size(rest) - 1)::binary>>
  end

  def to_document(%Document{} = document), do: {:ok, document}

  def to_document(pairs) when is_list(pairs) or (is_map(pairs) and not is_struct(pairs)) do
    document =
      pairs
      |> Enum.map(fn {name, value} -> {to_string(name), value} end)
      |> Document.new()

    {:ok, document}
  rescue
    _error in [ArgumentError, FunctionClauseError] -> {:error, document_error(pairs)}
  end

  def to_document(other), do: {:error, document_error(other)}

  defp document_error(given) do
    bad_option(
      "A document is a Hoarddb.Bson.Document or a keyword list of {name, Hoarddb.Bson.Value} " <>
        "pairs, and #{inspect(given)} is not. Fix: pass [Name: Hoarddb.Bson.Value.string(\"Ada\")]."
    )
  end

  ## errors

  def bad_option(message), do: Error.new(:bad_option, message)

  def refused(code_name, message), do: Error.new(:refused, message, code_name: code_name)

  ## sending

  # One keyed request. `build` gets the bucket's header and returns the write or
  # read to send, `{:undeclared, message}` or `{:error, error}`; it is pure, since
  # a resend calls it again.
  def keyed(%{client: client, database: database, name: name}, encoded, write?, options, build) do
    deadline = if write?, do: Keyword.get(options, :deadline_ms, 0), else: 0

    builder = fn %Context{header: header} = context ->
      case build.(header) do
        {:ok, item} -> payload(item, context, deadline, write?)
        other -> other
      end
    end

    Client.request(
      client,
      {database, name},
      encoded,
      builder,
      Keyword.take(options, [:request_id, :timeout])
    )
  end

  defp payload(item, %Context{epoch: epoch, state_seq: state_seq}, deadline, write?) do
    prologue = %Prologue{epoch: epoch, state_seq: state_seq, deadline_ms: deadline}

    bytes =
      case item do
        %Keyed.Write{} -> Keyed.encode(%Keyed.Request{prologue: prologue, write: item})
        %KeyedRead.Read{} -> KeyedRead.encode(%KeyedRead.Request{prologue: prologue, read: item})
      end

    {:ok, %{write: write?, payload: bytes}}
  rescue
    error in [Keyed.Refusal, Canonical.Refusal, ProtocolError, ArgumentError] ->
      {:error, bad_option(Exception.message(error))}
  end

  ## replies

  # Decodes the payload of an answered request and shapes it with `shape`; a
  # payload the node should not have sent is `:bad_reply`, never a raise.
  def answer({:ok, payload}, shape) do
    {:ok, shape.(Reply.decode(payload))}
  rescue
    error in [Reply.Refusal, ProtocolError, MatchError] ->
      {:error,
       Error.new(
         :bad_reply,
         "The node's answer is not a ring reply (#{Exception.message(error)}). Fix: check " <>
           "that the node and the driver speak the same protocol version."
       )}
  end

  def answer({:error, _error} = error, _shape), do: error

  def write_result(reply) do
    %Hoarddb.WriteResult{
      outcome: Reply.write_outcome(reply) || "",
      copies: Reply.copies_confirmed(reply) || 0,
      position: position(reply),
      deduped: Reply.deduped(reply),
      not_applied: Reply.write_outcome(reply) == "not_applied",
      reason: Reply.reason(reply) || "",
      guard_field: Reply.guard_field(reply) || "",
      document: document(Reply.document(reply)),
      document_truncated: Reply.document_truncated(reply)
    }
  end

  defp position(reply) do
    case Reply.position(reply) do
      nil -> ""
      position -> Reply.Position.text(position)
    end
  end

  defp document(nil), do: nil
  defp document(<<>>), do: nil
  defp document(bytes), do: Reader.read(bytes)

  def one_document(reply) do
    case {Reply.found(reply), Reply.elements(reply)} do
      {true, [bytes]} -> Reader.read(bytes)
      _ -> nil
    end
  end

  def documents(reply), do: Enum.map(Reply.elements(reply), &Reader.read/1)

  def element_page(reply) do
    %Hoarddb.ElementPage{
      elements: documents(reply),
      keys: Reply.keys(reply),
      priorities: Reply.priorities(reply),
      more: Reply.more(reply),
      cursor: Reply.cursor(reply)
    }
  end

  def entries(reply), do: take_entries(Reply.entries(reply) || <<>>, [])

  # One record: the 2-byte slot, then the encoded id and the stored document, each
  # with its length as a uvarint.
  defp take_entries(<<>>, taken), do: Enum.reverse(taken)

  defp take_entries(<<_slot::binary-size(2), rest::binary>>, taken) do
    {id, rest} = sized(rest)
    {body, rest} = sized(rest)
    entry = %Hoarddb.Entry{id: decode_id(id), body: Reader.read(body)}
    take_entries(rest, [entry | taken])
  end

  defp take_entries(_cut_off, _taken) do
    raise Reply.Refusal,
      message: "a list record is cut off before its slot ends. Fix: check the protocol version."
  end

  defp sized(bytes) do
    {length, width} = Uvarint.read(bytes)
    <<_width::binary-size(width), rest::binary>> = bytes

    if length > byte_size(rest) do
      raise Reply.Refusal,
        message:
          "a list field of #{length} bytes has only #{byte_size(rest)} left. Fix: check the " <>
            "protocol version."
    end

    <<taken::binary-size(length), rest::binary>> = rest
    {taken, rest}
  end
end
