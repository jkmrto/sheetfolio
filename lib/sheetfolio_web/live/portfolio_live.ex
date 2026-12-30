defmodule SheetfolioWeb.PortfolioLive do
  use SheetfolioWeb, :live_view

  alias SheetfolioWeb.NumberFormat

  alias Sheetfolio.AssetCategories
  alias Sheetfolio.EquitoTransactions
  alias Sheetfolio.Homes
  alias Sheetfolio.UrbanitaeTransactions

  @ranges ~w(1w 1m 3m 1y ytd all)
  @history_views ~w(stacked share lines)

  # Assigned per category, never by rank, so a slice keeps its colour as the
  # allocation shifts. Same hues the Cash and Expenses charts use.
  @category_colors %{
    "Oro/Plata" => "#eda100",
    "Indexados" => "#2a78d6",
    "Inmobiliario" => "#e34948",
    "Renta fija corto plazo" => "#1baf7a",
    "Efectivo" => "#0aa2c0",
    "Custom Stocks" => "#4a3aa7",
    "Bitcoin" => "#eb6834",
    "Indexado Sectorial" => "#9333ea",
    "Renta fija largo plazo" => "#9c8400"
  }
  @other_color "#94a3b8"

  def mount(_params, session, socket) do
    if session["authenticated"] != true do
      {:ok, push_navigate(socket, to: "/login")}
    else
      socket =
        assign(socket,
          authenticated: true,
          snapshots: [],
          cash: [],
          urbanitae_by_date: %{},
          equito_by_date: %{},
          homes: [],
          include_home: false,
          dividends: 0.0,
          range: "1m",
          allocation: [],
          # The snapshot the allocation card is showing, or nil for the latest.
          travel: nil,
          travel_slices: [],
          category_history: nil,
          history_view: "stacked",
          history_range: "1m"
        )

      if connected?(socket) do
        snapshots =
          Mongo.find(:mongo, "portfolio_snapshots", %{},
            sort: %{date: 1},
            projection: %{date: 1, total_value: 1, total_invested: 1, total_realized: 1, partial: 1}
          )
          |> Enum.to_list()

        cash =
          Mongo.find(:mongo, "cash_snapshots", %{},
            sort: %{date: 1},
            projection: %{date: 1, total: 1}
          )
          |> Enum.to_list()

        transactions = UrbanitaeTransactions.all()
        equito = EquitoTransactions.all()

        {allocation, portfolio_mix} = allocation(transactions, equito)

        # Re-reading every snapshot with its positions costs ~1.5s, so the page
        # renders first and the category history arrives after.
        send(self(), :load_category_history)

        {:ok,
         assign(socket,
           snapshots: snapshots,
           cash: cash,
           urbanitae_by_date: urbanitae_by_date(snapshots, transactions),
           equito_by_date: equito_by_date(snapshots, equito),
           homes: Homes.all(),
           allocation: allocation,
           travel_slices: allocation,
           portfolio_mix: portfolio_mix,
           dividends: Sheetfolio.Dividends.total(Sheetfolio.Dividends.all())
         )}
      else
        {:ok, socket}
      end
    end
  end

  # The latest snapshot already carries each position's value, so the
  # allocation needs no price fetching. Cash, Urbanitae and Equito aren't
  # market positions, so each is folded in from its own source. The second
  # breakdown is the liquid side only — market positions plus cash, property
  # left out — and feeds the lines under the Portfolio value card.
  defp allocation(transactions, equito) do
    case Mongo.find_one(:mongo, "portfolio_snapshots", %{}, sort: %{date: -1}) do
      nil ->
        {[], []}

      doc ->
        categories = AssetCategories.get()

        liquid =
          (doc["positions"] || [])
          |> Enum.reject(&(&1["isin"] == "URBANITAE"))
          |> Enum.concat(cash_entries())

        positions =
          liquid
          |> Enum.concat(urbanitae_entries(transactions))
          |> Enum.concat(equito_entries(equito))

        {AssetCategories.breakdown(positions, categories),
         AssetCategories.breakdown(liquid, categories)}
    end
  end

  # The snapshot's Urbanitae figure is the spreadsheet's invested plus
  # cumulative gains, which counts yield that has already been repaid and now
  # sits in cash — so it overstates what is actually tied up in property. The
  # transaction ledger's outstanding balance is the money still in projects,
  # which is what an allocation should show.
  defp urbanitae_entries(transactions) do
    {outstanding, _earnings} =
      UrbanitaeTransactions.state_at(transactions, Date.to_iso8601(Date.utc_today()))

    [%{"isin" => "URBANITAE", "asset" => "Urbanitae", "value" => Float.round(outstanding, 2)}]
  end

  # Equito tokens are never sold back, so what's tied up in property is simply
  # what has been bought; the rent already paid out sits in cash.
  defp equito_entries(equito) do
    {outstanding, _earnings} =
      EquitoTransactions.state_at(equito, Date.to_iso8601(Date.utc_today()))

    [%{"isin" => "EQUITO", "asset" => "Equito", "value" => outstanding}]
  end

  defp cash_entries do
    case Mongo.find_one(:mongo, "cash_snapshots", %{}, sort: %{date: -1}) do
      nil -> []
      doc -> Enum.map(doc["sources"] || [], &cash_entry/1)
    end
  end

  defp cash_entry(source) do
    %{"isin" => "EFECTIVO", "asset" => source["name"], "value" => source["amount"]}
  end

  defp category_color(category), do: Map.get(@category_colors, category, @other_color)

  # Cash has no line on the history page — its record is the cash page.
  defp category_history_path("Efectivo"), do: "/cash?range=all"

  defp category_history_path(category),
    do: "/history?" <> URI.encode_query(view: "category", key: category, range: "all")

  def handle_info(:load_category_history, socket) do
    {:noreply, assign(socket, category_history: category_history(socket.assigns))}
  end

  # One point per recorded snapshot, with Urbanitae and cash folded in the same
  # way the doughnut does so the two agree at the right-hand edge.
  defp category_history(%{
         cash: cash,
         urbanitae_by_date: urbanitae_by_date,
         equito_by_date: equito_by_date
       }) do
    categories = AssetCategories.get()

    Mongo.find(:mongo, "portfolio_snapshots", %{},
      sort: %{date: 1},
      projection: %{date: 1, "positions.isin": 1, "positions.value": 1}
    )
    |> Enum.map(&dated_positions(&1, cash, urbanitae_by_date, equito_by_date))
    |> AssetCategories.history(categories)
  end

  defp dated_positions(doc, cash, urbanitae_by_date, equito_by_date) do
    date = doc["date"]

    positions =
      (doc["positions"] || [])
      |> Enum.reject(&(&1["isin"] == "URBANITAE"))
      |> Enum.concat(urbanitae_at(urbanitae_by_date, date))
      |> Enum.concat(outstanding_at(equito_by_date, date, "EQUITO"))
      |> Enum.concat(cash_at_entry(cash, date))

    {date, positions}
  end

  defp outstanding_at(by_date, date, isin) do
    case Map.get(by_date, date) do
      {outstanding, _earnings} when outstanding > 0 ->
        [%{"isin" => isin, "value" => Float.round(outstanding, 2)}]

      _absent_or_empty ->
        []
    end
  end

  defp urbanitae_at(urbanitae_by_date, date) do
    case Map.get(urbanitae_by_date, date) do
      {outstanding, _earnings} when outstanding > 0 ->
        [%{"isin" => "URBANITAE", "value" => Float.round(outstanding, 2)}]

      _ ->
        []
    end
  end

  defp cash_at_entry(cash, date) do
    case cash_at(cash, date) do
      nil -> []
      amount -> [%{"isin" => "EFECTIVO", "value" => amount}]
    end
  end

  defp category_history_payload(history, view) do
    names = AssetCategories.history_categories(history)
    labels = Enum.map(history, & &1.date)
    # Named from the euro totals, so the bands keep their order across views.
    points = if view == "share", do: AssetCategories.shares(history), else: history

    %{
      labels: labels,
      stacked: view != "lines",
      metric: if(view == "share", do: "pct", else: "value"),
      datasets:
        Enum.map(names, fn name ->
          %{
            label: name,
            color: category_color(name),
            data: Enum.map(points, &Map.get(&1.totals, name, 0.0))
          }
        end)
    }
  end

  def handle_event("set_range", %{"range" => range}, socket) when range in @ranges do
    {:noreply, assign(socket, range: range)}
  end

  def handle_event("set_history_range", %{"range" => range}, socket) when range in @ranges do
    {:noreply, assign(socket, history_range: range)}
  end

  def handle_event("travel", %{"index" => index}, socket) do
    {:noreply, travel(socket, String.to_integer(index))}
  end

  def handle_event("travel_latest", _params, socket) do
    {:noreply, assign(socket, travel: nil, travel_slices: socket.assigns.allocation)}
  end

  def handle_event("toggle_home", _params, socket) do
    {:noreply, assign(socket, include_home: !socket.assigns.include_home)}
  end

  def handle_event("set_history_view", %{"view" => view}, socket) when view in @history_views do
    {:noreply, assign(socket, history_view: view)}
  end

  # The last stop is the live allocation rather than its snapshot, so the slider
  # ends where the page starts.
  defp travel(%{assigns: %{category_history: history, allocation: allocation}} = socket, index)
       when index >= 0 and index < length(history) - 1 do
    slices =
      history
      |> Enum.at(index)
      |> Map.fetch!(:totals)
      |> AssetCategories.slices(Enum.map(allocation, & &1.category))

    assign(socket, travel: index, travel_slices: slices)
  end

  defp travel(socket, _index) do
    assign(socket, travel: nil, travel_slices: socket.assigns.allocation)
  end

  defp last_stop(nil), do: 0
  defp last_stop(history), do: max(length(history) - 1, 0)

  defp travel_label(nil, _history), do: "Latest"

  defp travel_label(index, history) do
    history |> Enum.at(index) |> Map.fetch!(:date) |> Date.from_iso8601!() |> Calendar.strftime("%d/%m/%Y")
  end

  def render(assigns) do
    ~H"""
    <%= if @snapshots == [] do %>
      <div class="chart-container" style="color:#64748b;font-size:0.9rem;">
        No snapshots recorded yet. History accumulates one point per day once the recorder runs.
      </div>
    <% else %>
      <style>
        .range-row { display: flex; margin-bottom: 1rem; }
        .range-toggle { display: flex; border: 1px solid #e2e8f0; border-radius: 6px; overflow: hidden; }
        .range-toggle button { border: none; background: white; color: #475569; padding: 0.35rem 0.8rem; font-size: 0.82rem; cursor: pointer; }
        .range-toggle button.selected { background: #1e293b; color: white; }
        .alloc { display: flex; flex-wrap: wrap; gap: 2rem; align-items: center; margin-top: 1.5rem; }
        .alloc-chart { flex: 0 0 260px; max-width: 260px; }
        .alloc-legend { flex: 1 1 320px; min-width: 280px; }
        /* Full screen: the donut grows into the height the panel gives the row,
           and the legend beside it scrolls if the categories outrun it. */
        .expand-panel.expanded .alloc { min-height: 0; align-items: stretch; }
        .expand-panel.expanded .alloc-chart { flex: 1 1 40%; max-width: none; }
        .expand-panel.expanded .alloc-legend { overflow: auto; }
        .alloc-title { font-size: 0.85rem; font-weight: 600; color: #64748b; text-transform: uppercase; letter-spacing: 0.05em; margin-bottom: 1rem; }
        .alloc-legend table { width: 100%; border-collapse: collapse; font-size: 0.88rem; font-variant-numeric: tabular-nums; }
        .alloc-legend td { padding: 0.35rem 0.5rem; border-bottom: 1px solid #f1f5f9; }
        .alloc-legend tr:last-child td { border-bottom: none; }
        .alloc-legend td.num { text-align: right; white-space: nowrap; }
        .alloc-legend td.pct { text-align: right; white-space: nowrap; color: #64748b; width: 3.5rem; }
        .alloc-legend tfoot td { font-weight: 600; border-top: 2px solid #e2e8f0; }
        .alloc-dot { display: inline-block; width: 0.65rem; height: 0.65rem; border-radius: 50%; margin-right: 0.5rem; vertical-align: middle; }
        .travel { display: flex; align-items: center; gap: 0.75rem; }
        .travel form { flex: 1; }
        .travel input { display: block; width: 100%; accent-color: #1e293b; cursor: pointer; }
        .travel-date { font-size: 0.88rem; font-weight: 600; font-variant-numeric: tabular-nums; min-width: 5.5rem; }
        .travel button { border: 1px solid #e2e8f0; background: white; color: #475569; border-radius: 6px; padding: 0.35rem 0.8rem; font-size: 0.82rem; cursor: pointer; }
        .travel button:disabled { color: #cbd5e1; cursor: default; }
        .alloc-loading { color: #94a3b8; font-size: 0.9rem; padding: 2rem 0; text-align: center; }
        .alloc-controls { display: flex; flex-wrap: wrap; gap: 0.75rem; margin-bottom: 1rem; }
        .kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); gap: 1rem; margin-bottom: 1.5rem; }
        .kpi { background: white; border-radius: 12px; padding: 1.1rem 1.25rem; box-shadow: 0 1px 4px rgba(0,0,0,0.08); }
        .kpi-label { font-size: 0.72rem; color: #94a3b8; text-transform: uppercase; letter-spacing: 0.05em; margin-bottom: 0.35rem; }
        .kpi-label-row { display: flex; align-items: center; justify-content: space-between; gap: 0.5rem; }
        .kpi-toggle { border: 1px solid #e2e8f0; background: white; color: #94a3b8; border-radius: 999px; padding: 0.1rem 0.55rem; font-size: 0.66rem; text-transform: none; letter-spacing: 0; cursor: pointer; }
        .kpi-toggle.on { background: #1e293b; border-color: #1e293b; color: white; }
        .kpi-value { font-size: 1.35rem; font-weight: 700; color: #0f172a; }
        .kpi-sub { font-size: 0.78rem; color: #64748b; margin-top: 0.3rem; }
        .kpi-sub + .kpi-sub { margin-top: 0.1rem; }
        .kpi-mix { display: flex; align-items: center; gap: 0.4rem; color: inherit; text-decoration: none; }
        .kpi-mix:hover { color: #1e293b; }
        .kpi-mix:hover .kpi-name { text-decoration: underline; }
        .kpi-sub:not(.kpi-mix) + .kpi-mix { margin-top: 0.4rem; }
        .kpi-dot { width: 0.5rem; height: 0.5rem; border-radius: 50%; flex: none; }
        .kpi-pct { margin-left: auto; font-variant-numeric: tabular-nums; }
        .kpi-up { color: #16a34a; font-weight: 600; }
        .kpi-down { color: #dc2626; font-weight: 600; }
        .kpi-warn { background: #fffbeb; border: 1px solid #fde68a; color: #b45309; border-radius: 8px; padding: 0.55rem 0.9rem; font-size: 0.82rem; margin-bottom: 1.5rem; }
        .kpi-compare { display: block; text-decoration: none; color: inherit; }
        .kpi-compare:hover .kpi-sub { text-decoration: underline; }
      </style>

      <% k = kpis(assigns) %>
      <%= if k do %>
        <div class="kpis">
          <div class="kpi">
            <div class="kpi-label kpi-label-row">
              Net worth
              <%= if @homes != [] do %>
                <button class={["kpi-toggle", @include_home && "on"]} phx-click="toggle_home" title="Add my equity in my home">
                  Include home
                </button>
              <% end %>
            </div>
            <div class="kpi-value"><%= eur(k.net_worth) %></div>
            <%= if k.day_change == nil and k.week_change == nil and k.peak == nil do %>
              <div class="kpi-sub">portfolio + cash + Urbanitae + Equito<%= if @include_home, do: " + home" %></div>
            <% end %>
            <%= for {change, label, period} <- [{k.day_change, "vs yesterday", "1d"}, {k.week_change, "vs last week", "1w"}] do %>
              <%= if change do %>
                <.link navigate={"/comparison?period=#{period}"} class="kpi-compare" title="Compare holdings over this period">
                  <div class="kpi-sub">
                    <span class={delta_class(change.amount)}>
                      <%= arrow(change.amount) %> <%= signed(change.amount) %>
                    </span>
                    <%= if change.pct, do: "(#{signed_pct(change.pct)})" %> <%= label %>
                  </div>
                </.link>
              <% end %>
            <% end %>
            <%= if k.peak do %>
              <div class="kpi-sub">
                <%= if k.peak.at_peak do %>
                  <span class="kpi-up">▲ at its all-time high</span>
                <% else %>
                  <span class={delta_class(k.peak.amount)}>
                    <%= arrow(k.peak.amount) %> <%= signed(k.peak.amount) %>
                  </span>
                  <%= if k.peak.pct, do: "(#{signed_pct(k.peak.pct)})" %> vs peak <%= k.peak.from %>
                <% end %>
              </div>
            <% end %>
          </div>
          <div class="kpi">
            <div class="kpi-label">Portfolio value</div>
            <div class="kpi-value"><%= eur(k.value) %></div>
            <div class="kpi-sub"><%= eur(k.invested) %> invested</div>
            <%= for slice <- @portfolio_mix do %>
              <a class="kpi-sub kpi-mix" href={category_history_path(slice.category)}>
                <span class="kpi-dot" style={"background: #{category_color(slice.category)}"}></span>
                <span class="kpi-name"><%= slice.category %></span>
                <span class="kpi-pct"><%= NumberFormat.number(slice.pct, 1) %>% · <%= keur(slice.value) %></span>
              </a>
            <% end %>
          </div>
          <div class="kpi">
            <div class="kpi-label">Total earnings</div>
            <div class={"kpi-value #{delta_class(k.earnings)}"}><%= signed(k.earnings) %></div>
            <div class="kpi-sub"><%= eur(k.realized) %> realized</div>
            <div class="kpi-sub"><%= eur(k.unrealized) %> unrealized</div>
            <div class="kpi-sub"><%= eur(k.dividends) %> dividends</div>
            <div class="kpi-sub"><%= eur(k.urbanitae) %> Urbanitae</div>
            <div class="kpi-sub"><%= eur(k.equito) %> Equito</div>
          </div>
        </div>

        <%= if k.partial do %>
          <div class="kpi-warn">
            ⚠ The <%= k.date %> snapshot is partial — at least one position was priced from an
            earlier day, so these figures may be slightly stale.
          </div>
        <% end %>
      <% end %>

      <div class="range-row">
        <div class="range-toggle">
          <%= for {value, label} <- range_options() do %>
            <button class={if @range == value, do: "selected"} phx-click="set_range" phx-value-range={value}>{label}</button>
          <% end %>
        </div>
      </div>

      <div class="expand-panel" id="panel-2" phx-hook="ExpandPanel">
        <button class="expand-btn" aria-label="Toggle full screen"></button>
        <div class="chart-container" id="portfolio-chart" phx-hook="HistoryChart" data-chart={Jason.encode!(chart_payload(filter_range(@snapshots, @range), filter_cash_range(@cash, @range), @urbanitae_by_date, @equito_by_date, home_by_date(%{include_home: @include_home, snapshots: @snapshots, homes: @homes})))}>
          <div id="portfolio-chart-canvas" phx-update="ignore">
            <canvas></canvas>
          </div>
        </div>
      </div>

      <%= if @allocation != [] do %>
        <div class="expand-panel" id="panel-3" phx-hook="ExpandPanel">
          <button class="expand-btn" aria-label="Toggle full screen"></button>
          <div class="chart-container" style="margin-top:1.5rem;">
            <div class="alloc-title">Allocation by category</div>
            <div class="travel">
              <span class="travel-date"><%= travel_label(@travel, @category_history) %></span>
              <form id="travel-form" phx-change="travel">
                <input
                  type="range"
                  id="travel-slider"
                  name="index"
                  min="0"
                  max={last_stop(@category_history)}
                  value={@travel || last_stop(@category_history)}
                  disabled={last_stop(@category_history) == 0}
                  aria-label="Allocation date"
                  aria-valuetext={travel_label(@travel, @category_history)}
                />
              </form>
              <button phx-click="travel_latest" disabled={@travel == nil}>Latest</button>
            </div>
            <div class="alloc">
              <div class="alloc-chart" id="allocation-chart" phx-hook="CategoryPie" data-chart={Jason.encode!(allocation_payload(@travel_slices))}>
                <div id="allocation-chart-canvas" phx-update="ignore">
                  <canvas></canvas>
                </div>
              </div>
              <div class="alloc-legend">
                <table>
                  <tbody>
                    <%= for slice <- @travel_slices do %>
                      <tr>
                        <td>
                          <span class="alloc-dot" style={"background:#{category_color(slice.category)}"}></span><%= slice.category %>
                        </td>
                        <td class="num"><%= format_eur(slice.value) %></td>
                        <td class="pct"><%= NumberFormat.number(slice.pct, 1) %>%</td>
                      </tr>
                    <% end %>
                  </tbody>
                  <tfoot>
                    <tr>
                      <td>Total</td>
                      <td class="num"><%= format_eur(allocation_total(@travel_slices)) %></td>
                      <td class="pct"></td>
                    </tr>
                  </tfoot>
                </table>
              </div>
            </div>
          </div>
        </div>

        <div class="expand-panel" id="panel-4" phx-hook="ExpandPanel">
          <button class="expand-btn" aria-label="Toggle full screen"></button>
          <div class="chart-container" style="margin-top:1.5rem;">
            <div class="alloc-title">Allocation history</div>
            <div class="alloc-controls">
              <div class="range-toggle">
                <%= for {value, label} <- history_view_options() do %>
                  <button class={if @history_view == value, do: "selected"} phx-click="set_history_view" phx-value-view={value}>{label}</button>
                <% end %>
              </div>
              <div class="range-toggle">
                <%= for {value, label} <- range_options() do %>
                  <button class={if @history_range == value, do: "selected"} phx-click="set_history_range" phx-value-range={value}>{label}</button>
                <% end %>
              </div>
            </div>
            <%= if @category_history == nil do %>
              <div class="alloc-loading">Loading category history…</div>
            <% else %>
              <div id="category-history-chart" phx-hook="CategoryHistoryChart" data-chart={Jason.encode!(category_history_payload(filter_history(@category_history, @history_range), @history_view))}>
                <div id="category-history-canvas" phx-update="ignore">
                  <canvas></canvas>
                </div>
              </div>
            <% end %>
          </div>
        </div>
      <% end %>
    <% end %>
    """
  end

  defp filter_history(history, "all"), do: history

  defp filter_history(history, range) do
    cutoff = range |> cutoff_date(Date.utc_today()) |> Date.to_iso8601()
    Enum.filter(history, &(&1.date >= cutoff))
  end

  defp allocation_total(allocation) do
    allocation |> Enum.reduce(0.0, &(&1.value + &2)) |> Float.round(2)
  end

  defp allocation_payload(allocation) do
    %{
      labels: Enum.map(allocation, & &1.category),
      values: Enum.map(allocation, & &1.value),
      colors: Enum.map(allocation, &category_color(&1.category))
    }
  end

  defp format_eur(value), do: NumberFormat.eur(value)

  # Thousands with one decimal: 59812.4 → "59,8k".
  defp keur(value), do: NumberFormat.number(value / 1000, 1) <> "k"

  defp eur(value), do: NumberFormat.eur(value)

  defp signed(value), do: NumberFormat.signed_eur(value)

  defp signed_pct(value), do: NumberFormat.signed_pct(value)

  defp delta_class(nil), do: ""
  defp delta_class(value) when value >= 0, do: "kpi-up"
  defp delta_class(_value), do: "kpi-down"

  defp arrow(value) when value >= 0, do: "▲"
  defp arrow(_value), do: "▼"

  defp range_options, do: [{"1w", "1W"}, {"1m", "1M"}, {"3m", "3M"}, {"1y", "1Y"}, {"ytd", "YTD"}, {"all", "All"}]

  defp history_view_options, do: [{"stacked", "Cumulative"}, {"share", "Share (%)"}, {"lines", "By category"}]

  defp filter_range(snapshots, "all"), do: snapshots

  defp filter_range(snapshots, range) do
    cutoff = range |> cutoff_date(Date.utc_today()) |> Date.to_iso8601()
    Enum.filter(snapshots, &(&1["date"] >= cutoff))
  end

  # cash_at/2 walks the full history to find the latest ≤ date, so we keep
  # all cash points earlier than the cutoff too — otherwise the first
  # snapshot in the window would have no cash value.
  defp filter_cash_range(cash, _range), do: cash

  defp cutoff_date("1w", today), do: Date.shift(today, day: -7)
  defp cutoff_date("1m", today), do: Date.shift(today, month: -1)
  defp cutoff_date("3m", today), do: Date.shift(today, month: -3)
  defp cutoff_date("1y", today), do: Date.shift(today, year: -1)
  defp cutoff_date("ytd", today), do: Date.new!(today.year, 1, 1)

  defp chart_payload(snapshots, cash, urbanitae, equito, home) do
    %{
      metric: "value",
      title: "Portfolio Evolution",
      datasets: [
        %{label: "Net worth (€)", color: "#4a3aa7", data: total_with_cash_points(snapshots, cash, urbanitae, equito, home)},
        %{label: "Portfolio (€)", color: "#2a78d6", fill: true, data: total_points(snapshots)},
        %{label: "Invested (€)", color: "#94a3b8", data: invested_points(snapshots)},
        %{label: "Property outstanding (€)", color: "#e34948", data: property_points(snapshots, urbanitae, equito)},
        %{label: "Cash (€)", color: "#eda100", data: cash_points(snapshots, cash)},
        %{label: "Earnings, realized + unrealized (€)", color: "#008300", fill: true, data: earnings_points(snapshots, urbanitae, equito)}
      ]
    }
  end

  defp total_points(snapshots) do
    for s <- snapshots, is_number(s["total_value"]) do
      %{x: s["date"], y: s["total_value"]}
    end
  end

  defp total_with_cash_points(snapshots, cash, urbanitae, equito, home) do
    for s <- snapshots, is_number(s["total_value"]), amount = cash_at(cash, s["date"]) do
      {out, _earn} = Map.get(urbanitae, s["date"], {0.0, 0.0})
      {equito_out, _equito_earn} = Map.get(equito, s["date"], {0.0, 0.0})
      home_equity = Map.get(home, s["date"], 0.0)
      %{x: s["date"], y: Float.round(s["total_value"] + amount + out + equito_out + home_equity, 2)}
    end
  end

  # My equity in my homes per snapshot date, only when the toggle asks for it:
  # it isn't money that can be spent, so net worth leaves it out by default.
  defp home_by_date(%{include_home: false}), do: %{}

  defp home_by_date(%{snapshots: snapshots, homes: homes}) do
    snapshots
    |> Enum.map(& &1["date"])
    |> Enum.uniq()
    |> Map.new(fn iso ->
      date = Date.from_iso8601!(iso)
      {iso, homes |> Enum.map(&Homes.equity_at(&1, date)) |> Enum.sum()}
    end)
  end

  # Headline figures for the top of the page. Everything comes from the same
  # sources the chart below already plots, so the cards and the lines can't
  # disagree: net worth is the purple line's latest point, and realized P&L is
  # the figure the recorder stored rather than a fresh replay of the operation
  # history, which this page never loads.
  defp kpis(%{snapshots: []}), do: nil

  defp kpis(assigns) do
    latest = List.last(assigns.snapshots)
    net =
      total_with_cash_points(
        assigns.snapshots,
        assigns.cash,
        assigns.urbanitae_by_date,
        assigns.equito_by_date,
        home_by_date(assigns)
      )
    invested = number(latest["total_invested"])
    value = number(latest["total_value"])
    realized = number(latest["total_realized"])
    unrealized = Float.round(value - invested, 2)
    {_outstanding, urbanitae} = Map.get(assigns.urbanitae_by_date, latest["date"], {0.0, 0.0})
    urbanitae = Float.round(urbanitae, 2)
    {_equito_outstanding, equito} = Map.get(assigns.equito_by_date, latest["date"], {0.0, 0.0})

    %{
      date: latest["date"],
      net_worth: net_worth(net),
      day_change: change_since(net, 1),
      week_change: change_since(net, 7),
      peak: peak_change(net),
      invested: invested,
      value: value,
      unrealized: unrealized,
      realized: realized,
      dividends: assigns.dividends,
      urbanitae: urbanitae,
      equito: equito,
      earnings: Float.round(realized + assigns.dividends + urbanitae + equito + unrealized, 2),
      partial: latest["partial"] == true
    }
  end

  defp net_worth([]), do: nil
  defp net_worth(points), do: List.last(points).y

  # Compares against the point `days` back on the calendar rather than N
  # entries back in the list, so a gap in recording can't silently turn a
  # "last week" comparison into a much older one.
  defp change_since(points, _days) when length(points) < 2, do: nil

  defp change_since(points, days) do
    current = List.last(points)
    cutoff = current.x |> Date.from_iso8601!() |> Date.shift(day: -days) |> Date.to_iso8601()

    case Enum.filter(points, &(&1.x <= cutoff)) do
      [] -> nil
      earlier -> delta(List.last(earlier), current)
    end
  end

  defp delta(previous, current) do
    change = Float.round(current.y - previous.y, 2)
    %{amount: change, pct: percentage(change, previous.y), from: previous.x}
  end

  # Distance from the best net worth ever recorded. Ties count as being at the
  # high, so a new peak reads as one rather than as a 0,00 € drawdown.
  defp peak_change(points) when length(points) < 2, do: nil

  defp peak_change(points) do
    current = List.last(points)
    peak = Enum.max_by(points, & &1.y)

    if peak.y <= current.y,
      do: %{at_peak: true, from: peak.x, amount: 0.0, pct: nil},
      else: peak |> delta(current) |> Map.put(:at_peak, false)
  end

  defp percentage(_change, base) when base in [0, 0.0] or base < 0, do: nil
  defp percentage(change, base), do: Float.round(change / base * 100, 2)

  defp number(value) when is_number(value), do: value * 1.0
  defp number(_value), do: 0.0

  # Both crowdfunding platforms hold the same kind of thing — capital tied up
  # in property — so they share one line rather than two flat ones.
  defp property_points(snapshots, urbanitae, equito) do
    for s <- snapshots, {out, _earn} = Map.get(urbanitae, s["date"], {nil, nil}), is_number(out) do
      {equito_out, _equito_earn} = Map.get(equito, s["date"], {0.0, 0.0})
      %{x: s["date"], y: Float.round(out + equito_out, 2)}
    end
  end

  defp invested_points(snapshots) do
    for s <- snapshots, is_number(s["total_invested"]) do
      %{x: s["date"], y: s["total_invested"]}
    end
  end

  defp cash_points(snapshots, cash) do
    for s <- snapshots, amount = cash_at(cash, s["date"]) do
      %{x: s["date"], y: amount}
    end
  end

  defp earnings_points(snapshots, urbanitae, equito) do
    for s <- snapshots, is_number(s["total_value"]) and is_number(s["total_invested"]) do
      unrealized = s["total_value"] - s["total_invested"]
      market_realized = s["total_realized"] || 0.0
      {_out, urb_earnings} = Map.get(urbanitae, s["date"], {0.0, 0.0})
      {_equito_out, equito_earnings} = Map.get(equito, s["date"], {0.0, 0.0})
      %{x: s["date"], y: Float.round(unrealized + market_realized + urb_earnings + equito_earnings, 2)}
    end
  end

  # Latest cash total recorded on or before the given date.
  defp cash_at(cash, date) do
    cash
    |> Enum.take_while(&(&1["date"] <= date))
    |> List.last()
    |> case do
      nil -> nil
      doc -> doc["total"]
    end
  end

  defp urbanitae_by_date(snapshots, transactions) do
    state_by_date(snapshots, &UrbanitaeTransactions.state_at(transactions, &1))
  end

  defp equito_by_date(snapshots, equito) do
    state_by_date(snapshots, &EquitoTransactions.state_at(equito, &1))
  end

  defp state_by_date(snapshots, state_at) do
    snapshots
    |> Enum.map(& &1["date"])
    |> Enum.uniq()
    |> Enum.map(&{&1, state_at.(&1)})
    |> Map.new()
  end
end
