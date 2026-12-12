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

defmodule Hoarddb.Link.CredentialTest do
  use ExUnit.Case, async: true

  alias Hoarddb.Auth.Scram.Parameters
  alias Hoarddb.Link.Credential
  alias Hoarddb.Link.Error

  @parameters %Parameters{iterations: 3, memory_kib: 65_536, parallelism: 1}
  @old {<<1::128>>, @parameters}
  @other {<<2::128>>, @parameters}

  test "a first sighting of a foreign salt is a lagging node and ends nothing" do
    credential = Credential.new("ada")

    assert {%Error{kind: :lagging_node, message: message}, credential} =
             Credential.foreign(credential, @old, "node-a:7433", 1_000)

    assert message =~ "ada"
    assert message =~ "node-a:7433"
    assert message =~ "Fix:"
    assert Credential.ended(credential) == nil
  end

  test "the same foreign salt again within 5 s from the same node is still lagging" do
    {_, credential} = Credential.foreign(Credential.new("ada"), @old, "node-a:7433", 1_000)

    assert {%Error{kind: :lagging_node}, credential} =
             Credential.foreign(credential, @old, "node-a:7433", 5_999)

    assert Credential.ended(credential) == nil
  end

  test "the same foreign salt again after 5 s ends the login as a changed password" do
    {_, credential} = Credential.foreign(Credential.new("ada"), @old, "node-a:7433", 1_000)

    assert {%Error{kind: :password_changed, message: message}, credential} =
             Credential.foreign(credential, @old, "node-a:7433", 6_000)

    assert message =~ ~s(password for user "ada" changed)
    assert message =~ "Fix:"
    assert %Error{kind: :password_changed} = Credential.ended(credential)
  end

  test "the same foreign salt from a second node ends the login at once" do
    {_, credential} = Credential.foreign(Credential.new("ada"), @old, "node-a:7433", 1_000)

    assert {%Error{kind: :password_changed}, credential} =
             Credential.foreign(credential, @old, "node-b:7433", 1_001)

    assert %Error{kind: :password_changed} = Credential.ended(credential)
  end

  test "a different foreign salt starts its own grace" do
    {_, credential} = Credential.foreign(Credential.new("ada"), @old, "node-a:7433", 1_000)

    assert {%Error{kind: :lagging_node}, credential} =
             Credential.foreign(credential, @other, "node-b:7433", 9_000)

    assert Credential.ended(credential) == nil
  end

  test "a login on the current salt discards the sighting" do
    {_, credential} = Credential.foreign(Credential.new("ada"), @old, "node-a:7433", 1_000)
    credential = Credential.accepted(credential)

    assert {%Error{kind: :lagging_node}, _credential} =
             Credential.foreign(credential, @old, "node-a:7433", 60_000)
  end

  test "keys fit only the salt and work factors they were derived at" do
    keys = %{salt: <<1::128>>, parameters: @parameters, keys: :derived}
    credential = Credential.keep(Credential.new("ada"), keys)

    assert Credential.derived(credential) == keys
    assert Credential.fits?(keys, @old)
    refute Credential.fits?(keys, @other)

    refute Credential.fits?(keys, {<<1::128>>, %{@parameters | iterations: 4}})
  end
end
