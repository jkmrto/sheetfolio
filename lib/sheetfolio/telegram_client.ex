defmodule Sheetfolio.TelegramClient do
  @moduledoc """
  Sends the login codes to the owner's Telegram chat through a bot. Configured
  by `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID`, which production requires.
  """
  require Logger

  def configured?, do: config() != nil

  def send_message(text) do
    %{token: token, chat_id: chat_id} = config()

    [
      url: "https://api.telegram.org/bot#{token}/sendMessage",
      json: %{chat_id: chat_id, text: text},
      receive_timeout: 10_000
    ]
    |> Keyword.merge(Application.get_env(:sheetfolio, :telegram_req_options, []))
    |> Req.post()
    |> result()
  end

  defp result({:ok, %{status: 200}}), do: :ok

  defp result({:ok, %{status: status, body: body}}) do
    Logger.error("Telegram refused the login code: #{status} #{inspect(body)}")
    :error
  end

  defp result({:error, reason}) do
    Logger.error("Telegram couldn't be reached: #{Exception.message(reason)}")
    :error
  end

  defp config, do: Application.get_env(:sheetfolio, :telegram)
end
