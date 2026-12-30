defmodule Sheetfolio.LoginCodesTest do
  use ExUnit.Case, async: true

  alias Sheetfolio.LoginCodes

  @now 1_000
  @ttl 5 * 60

  defp opened do
    {:ok, challenges} = LoginCodes.open(%{}, "a", "123456", @now)
    challenges
  end

  test "the right code works once" do
    assert {:ok, challenges} = LoginCodes.answer(opened(), "a", "123456", @now)
    assert {:gone, _} = LoginCodes.answer(challenges, "a", "123456", @now)
  end

  test "a code only answers its own challenge" do
    assert {:gone, _} = LoginCodes.answer(opened(), "b", "123456", @now)
    assert {:gone, _} = LoginCodes.answer(opened(), nil, "123456", @now)
  end

  test "a code expires" do
    assert {:ok, _} = LoginCodes.answer(opened(), "a", "123456", @now + @ttl - 1)
    assert {:gone, _} = LoginCodes.answer(opened(), "a", "123456", @now + @ttl)
  end

  test "five wrong answers spend the code" do
    challenges =
      Enum.reduce(1..5, opened(), fn _, acc ->
        {:wrong, acc} = LoginCodes.answer(acc, "a", "000000", @now)
        acc
      end)

    assert {:gone, _} = LoginCodes.answer(challenges, "a", "123456", @now)
  end

  test "only five challenges can be open until one expires" do
    challenges =
      Enum.reduce(1..5, %{}, fn n, acc ->
        {:ok, acc} = LoginCodes.open(acc, n, "123456", @now)
        acc
      end)

    assert {:too_many, _} = LoginCodes.open(challenges, 6, "123456", @now)
    assert {:ok, _} = LoginCodes.open(challenges, 6, "123456", @now + @ttl)
  end
end
