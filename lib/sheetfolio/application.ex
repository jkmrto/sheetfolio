defmodule Sheetfolio.Application do
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(children(), strategy: :one_for_one)
  end

  # Tests exercise the pure calculation layer, so they start nothing external.
  defp children do
    if Application.get_env(:sheetfolio, :start_services, true), do: services(), else: []
  end

  defp services do
    credentials = Application.fetch_env!(:sheetfolio, :google_credentials)

    source =
      {:service_account, credentials, scopes: ["https://www.googleapis.com/auth/spreadsheets"]}

    [
      # Google service-account auth for the Sheets API
      {Goth, name: Sheetfolio.Goth, source: source},
      # MongoDB Atlas connection, used for portfolio snapshot history
      {Mongo,
       [
         name: :mongo,
         url: Application.fetch_env!(:sheetfolio, :mongodb_uri),
         pool_size: 2,
         ssl_opts: [
           verify: :verify_peer,
           cacerts: :public_key.cacerts_get(),
           customize_hostname_check: [
             match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
           ]
         ]
       ]},
      # Runs the price/FX fetches that EarningsServer must not block on
      {Task.Supervisor, name: Sheetfolio.TaskSupervisor},
      # Caches the Gmail OAuth access token so every API call doesn't refresh it
      Sheetfolio.GmailToken,
      # Caches current/historical prices and FX rates, computes earnings on demand
      Sheetfolio.EarningsServer,
      # Caches the asset -> category mapping read from the spreadsheet
      Sheetfolio.AssetCategories,
      # Loads all operations from MyInvestor Gmail emails at boot, serves them from memory
      Sheetfolio.OperationsServer,
      # Writes a daily cash snapshot to MongoDB (boot + 21:00 UTC); auto-records the
      # Wise balance, carries the manually-entered sources forward
      Sheetfolio.CashRecorder,
      # Writes a daily portfolio snapshot to MongoDB (boot + 22:00 UTC)
      Sheetfolio.SnapshotRecorder,
      # Keeps the Urbanitae email cache current (boot + 23:00 UTC), which is what
      # feeds the "missing distribution" banner on /urbanitae
      Sheetfolio.UrbanitaeEmailSync,
      # Records Equito's monthly rent payouts from Gmail (boot + 12:00 UTC)
      Sheetfolio.EquitoEmailSync,
      # Counts wrong passwords and codes to slow down guessing at /login
      Sheetfolio.LoginThrottle,
      # Holds the one-time codes sent to Telegram for the second login step
      Sheetfolio.LoginCodes,
      # Checks every data source hourly, for the marker on the gear icon
      Sheetfolio.HealthMonitor,
      # Phoenix HTTP endpoint
      SheetfolioWeb.Endpoint
    ]
  end
end
