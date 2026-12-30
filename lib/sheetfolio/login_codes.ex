defmodule Sheetfolio.LoginCodes do
  @moduledoc """
  The one-time codes that make up the second login step. Each correct password
  opens a challenge with its own code, which is spent by the first right answer,
  by too many wrong ones, or by time.

  Held in memory on purpose: a restart only means asking for a new code.
  """
  use GenServer

  @ttl_seconds 5 * 60
  @max_tries 5
  # Caps the messages someone who has the password can trigger.
  @max_open 5

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Opens a challenge: `{:ok, id, code}`, or `:too_many` while enough are open."
  def issue, do: GenServer.call(__MODULE__, :issue)

  @doc "`:ok`, `:wrong` (try again) or `:gone` (a new code is needed)."
  def check(id, code), do: GenServer.call(__MODULE__, {:check, id, code})

  def open(challenges, id, code, now) do
    live = live(challenges, now)

    if map_size(live) < @max_open do
      {:ok, Map.put(live, id, %{code: code, issued_at: now, tries: 0})}
    else
      {:too_many, live}
    end
  end

  def answer(challenges, id, code, now) do
    live = live(challenges, now)
    judge(live, id, live[id], code)
  end

  # Spent challenges stay until they expire, so that they still count as open.
  defp judge(live, _id, nil, _code), do: {:gone, live}
  defp judge(live, _id, %{tries: tries}, _code) when tries >= @max_tries, do: {:gone, live}

  defp judge(live, id, challenge, code) do
    if Plug.Crypto.secure_compare(code, challenge.code) do
      {:ok, Map.delete(live, id)}
    else
      {:wrong, Map.put(live, id, %{challenge | tries: challenge.tries + 1})}
    end
  end

  defp live(challenges, now) do
    Map.filter(challenges, fn {_id, challenge} -> now - challenge.issued_at < @ttl_seconds end)
  end

  defp random_id, do: 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp random_code do
    <<number::64>> = :crypto.strong_rand_bytes(8)
    number |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
  end

  defp now, do: System.monotonic_time(:second)

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call(:issue, _from, challenges) do
    {id, code} = {random_id(), random_code()}

    case open(challenges, id, code, now()) do
      {:ok, challenges} -> {:reply, {:ok, id, code}, challenges}
      {:too_many, challenges} -> {:reply, :too_many, challenges}
    end
  end

  def handle_call({:check, id, code}, _from, challenges) do
    {result, challenges} = answer(challenges, id, code, now())
    {:reply, result, challenges}
  end
end
