import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"

const Hooks = {}

// Chart.js sizes a responsive canvas from its width, and the default 2:1 ratio
// leaves a phone with ~150px of height — most of it eaten by the legend, which
// wraps to three rows once the labels no longer fit side by side. Narrow
// viewports get a squarer chart and a tighter legend instead.
const narrow = () => window.innerWidth <= 768

// 1.234.567,89 everywhere. es-ES on its own leaves four-digit numbers ungrouped.
const number = (v, decimals = 2) => v.toLocaleString("es-ES", {
  minimumFractionDigits: decimals,
  maximumFractionDigits: decimals,
  useGrouping: "always"
})
const euros = (v, decimals = 2) => `${number(v, decimals)} €`
// Axis ticks are usually round, so they only show the decimals they have.
const tick = (v) => v.toLocaleString("es-ES", {maximumFractionDigits: 2, useGrouping: "always"})
const chartAspectRatio = () => narrow() ? 1 : 2

// A chart lifted over the viewport fills it, so it drops the aspect ratio that
// derives its height from its width and takes the panel's height instead.
const isExpanded = (el) => !!el.closest(".expand-panel.expanded")

// The panel can't reach into a chart's hook, so it says so on the DOM and the
// chart redraws itself at its new size.
const redrawOnExpand = (hook) => hook.el.addEventListener("expand:toggle", () => hook.render())

// Chart.js alters its canvas, so LiveView sees every chart as changed on any
// patch to the page. Only new data is worth a redraw.
const redrawOnNewData = (hook) => {
  if (hook.el.dataset.chart !== hook.drawn) hook.render()
}

// The DCA charts are built once in mounted() and updated in place, so they
// resize rather than redraw.
const resizeOnExpand = (hook) =>
  hook.el.addEventListener("expand:toggle", () => {
    hook.chart.options.maintainAspectRatio = !isExpanded(hook.el)
    hook.chart.resize()
  })
const legend = (position) => ({
  position,
  labels: narrow() ? {boxWidth: 10, boxHeight: 10, padding: 8, font: {size: 10}} : {}
})

// A table lifted over the whole viewport, which is the only way a wide one is
// readable on a phone. The class lives on the panel rather than in an assign,
// so no page has to track it — but a LiveView patch rewrites the class
// attribute it rendered, so the hook puts it back after every update.
Hooks.ExpandPanel = {
  mounted() {
    this.el.addEventListener("click", (e) => {
      const btn = e.target.closest(".expand-btn")
      // A panel inside a panel answers for its own button only.
      if (!btn || btn.closest(".expand-panel") !== this.el) return
      this.expanded = !this.expanded
      this.el.classList.toggle("expanded", this.expanded)
      this.el.querySelectorAll("[phx-hook]").forEach((el) => el.dispatchEvent(new Event("expand:toggle")))
    })
  },
  updated() { this.el.classList.toggle("expanded", !!this.expanded) }
}

Hooks.HistoryChart = {
  mounted() { redrawOnExpand(this); this.render() },
  updated() { redrawOnNewData(this) },
  destroyed() { if (this.chart) this.chart.destroy() },
  render() {
    this.drawn = this.el.dataset.chart
    const payload = JSON.parse(this.drawn)
    const isPct = payload.metric === "pct"
    const fmt = (v) => isPct ? `${number(v)}%` : euros(v)
    const axis = (v) => isPct ? `${tick(v)}%` : `${tick(v)} €`

    const datasets = payload.datasets.map((ds) => ({
      label: ds.label,
      data: ds.data,
      borderColor: ds.color,
      backgroundColor: ds.fill ? ds.color + "26" : ds.color,
      borderWidth: 2,
      pointRadius: ds.points === false || ds.data.length > 60 ? 0 : 3,
      pointHoverRadius: 6,
      fill: !!ds.fill,
      tension: 0.3,
      borderDash: ds.dash || [],
      yAxisID: ds.axis || "y"
    }))

    if (this.chart) this.chart.destroy()

    // A series an order of magnitude smaller than the rest (earnings against the
    // capital they sit on) asks for the right-hand scale, so it isn't flattened
    // onto the floor of a shared one.
    const rightAxis = payload.datasets.some((ds) => ds.axis === "y1")

    // payload.labels switches the x axis from time scale to categories (e.g. month names)
    const xScale = payload.labels
      ? {title: {display: true, text: payload.xTitle || "Month"}}
      : {
          type: "time",
          time: {minUnit: "day", unit: payload.timeUnit, tooltipFormat: "dd/MM/yyyy", displayFormats: {day: "dd MMM", month: "MMM yyyy"}},
          title: {display: true, text: "Date"}
        }

    const ctx = this.el.querySelector("canvas").getContext("2d")
    // Only charts that ask for it become clickable; the rest keep no handler.
    const pushOnClick = payload.clickEvent
      ? (evt, _els, chart) => {
          const points = chart.getElementsAtEventForMode(evt, "index", {intersect: false}, true)
          if (!points.length) return
          const point = chart.data.datasets[points[0].datasetIndex].data[points[0].index]
          const date = point && point.x
          if (date) this.pushEvent(payload.clickEvent, {date: String(date).slice(0, 10)})
        }
      : undefined

    this.chart = new Chart(ctx, {
      type: "line",
      data: {labels: payload.labels, datasets},
      options: {
        responsive: true,
        aspectRatio: chartAspectRatio(),
        maintainAspectRatio: !isExpanded(this.el),
        onClick: pushOnClick,
        interaction: {mode: "index", intersect: false},
        plugins: {
          legend: legend("top"),
          title: {display: true, text: payload.title || (isPct ? "Gain/Loss evolution (%)" : "Value evolution (€)"), font: {size: narrow() ? 14 : 18}},
          tooltip: {
            callbacks: {
              label: (ctx) => `${ctx.dataset.label}: ${fmt(ctx.parsed.y)}`
            }
          }
        },
        scales: {
          x: xScale,
          y: {
            ticks: {callback: axis}
          },
          ...(rightAxis ? {y1: {position: "right", grid: {drawOnChartArea: false}, ticks: {callback: axis}}} : {})
        }
      }
    })
  }
}

// One bar per month, months with nothing due included, so gaps between payouts
// read as time. Hovering anywhere in a month lists the projects paying in it.
Hooks.PayoutsChart = {
  mounted() { redrawOnExpand(this); this.render() },
  updated() { this.render() },
  destroyed() { if (this.chart) this.chart.destroy() },
  render() {
    const payload = JSON.parse(this.el.dataset.chart)
    if (this.chart) this.chart.destroy()

    this.chart = new Chart(this.el.querySelector("canvas").getContext("2d"), {
      type: "bar",
      data: {
        labels: payload.labels,
        datasets: [{data: payload.amounts, backgroundColor: "#2a78d6", borderRadius: 4, maxBarThickness: 28}]
      },
      options: {
        responsive: true,
        aspectRatio: chartAspectRatio(),
        maintainAspectRatio: !isExpanded(this.el),
        interaction: {mode: "index", intersect: false},
        plugins: {
          legend: {display: false},
          title: {display: true, text: payload.title, font: {size: narrow() ? 14 : 18}},
          tooltip: {
            callbacks: {
              label: (ctx) => ctx.parsed.y ? `Total: ${payload.totals[ctx.dataIndex]}` : "Nothing expected",
              afterLabel: (ctx) => payload.projects[ctx.dataIndex]
            }
          }
        },
        scales: {
          x: {grid: {display: false}, ticks: {autoSkip: true, maxRotation: 0}},
          y: {beginAtZero: true, ticks: {callback: (v) => `${tick(v)} €`}}
        }
      }
    })
  }
}

// Income, expenses and savings side by side for each month. Savings can dip
// below zero, so the axis isn't pinned to it.
Hooks.SavingsChart = {
  mounted() { redrawOnExpand(this); this.render() },
  updated() { this.render() },
  destroyed() { if (this.chart) this.chart.destroy() },
  render() {
    const payload = JSON.parse(this.el.dataset.chart)
    if (this.chart) this.chart.destroy()

    this.chart = new Chart(this.el.querySelector("canvas").getContext("2d"), {
      type: "bar",
      data: {
        labels: payload.labels,
        datasets: payload.datasets.map((ds) => ({
          label: ds.label,
          data: ds.data,
          backgroundColor: ds.color,
          borderColor: "#ffffff",
          borderWidth: {left: 1, right: 1},
          borderRadius: 4,
          maxBarThickness: 22
        }))
      },
      options: {
        responsive: true,
        aspectRatio: chartAspectRatio(),
        maintainAspectRatio: !isExpanded(this.el),
        interaction: {mode: "index", intersect: false},
        plugins: {
          legend: legend("top"),
          title: {display: true, text: payload.title, font: {size: narrow() ? 14 : 18}},
          tooltip: {
            callbacks: {
              label: (ctx) => `${ctx.dataset.label}: ${euros(ctx.parsed.y)}`,
              footer: (items) => `Savings rate: ${number(payload.rates[items[0].dataIndex], 1)}%`
            }
          }
        },
        scales: {
          x: {grid: {display: false}, ticks: {autoSkip: true, maxRotation: 0}},
          y: {grace: "5%", ticks: {callback: (v) => `${tick(v)} €`}}
        }
      }
    })
  }
}

Hooks.CategoryPie = {
  mounted() { redrawOnExpand(this); this.render() },
  // The time slider updates this many times a second, so the slices move to
  // their new sizes instead of the chart being rebuilt.
  updated() {
    const {labels, values, colors} = JSON.parse(this.el.dataset.chart)
    this.chart.data.labels = labels
    this.chart.data.datasets[0].data = values
    this.chart.data.datasets[0].backgroundColor = colors
    this.chart.update()
  },
  destroyed() { if (this.chart) this.chart.destroy() },
  render() {
    const {labels, values, colors} = JSON.parse(this.el.dataset.chart)

    if (this.chart) this.chart.destroy()

    const ctx = this.el.querySelector("canvas").getContext("2d")
    this.chart = new Chart(ctx, {
      type: "doughnut",
      data: {
        labels,
        datasets: [{
          data: values,
          backgroundColor: colors,
          // A surface-coloured gap keeps adjacent slices separable, which
          // matters more than usual with this many categories.
          borderColor: "#ffffff",
          borderWidth: 2
        }]
      },
      options: {
        responsive: true,
        maintainAspectRatio: !isExpanded(this.el),
        cutout: "55%",
        animation: {duration: 300},
        plugins: {
          // The table beside the chart already names every slice with its
          // value and share, so a second legend would just repeat it.
          legend: {display: false},
          tooltip: {
            callbacks: {
              label: (ctx) => {
                const v = ctx.parsed
                const total = ctx.dataset.data.reduce((a, b) => a + b, 0)
                const pct = total > 0 ? v / total * 100 : 0
                return `${ctx.label}: ${euros(v)} (${number(pct, 1)}%)`
              }
            }
          }
        }
      }
    })
  }
}

Hooks.CategoryHistoryChart = {
  mounted() { redrawOnExpand(this); this.render() },
  updated() { redrawOnNewData(this) },
  destroyed() { if (this.chart) this.chart.destroy() },
  render() {
    this.drawn = this.el.dataset.chart
    const payload = JSON.parse(this.drawn)
    const isPct = payload.metric === "pct"
    const fmt = (v) => isPct ? `${number(v, 1)}%` : euros(v, 0)
    // Stacked: filled bands whose heights add up to the portfolio. Unstacked:
    // one line per category read against a shared axis, so the fills would
    // hide each other.
    const stacked = payload.stacked

    if (this.chart) this.chart.destroy()

    const ctx = this.el.querySelector("canvas").getContext("2d")
    this.chart = new Chart(ctx, {
      type: "line",
      data: {
        labels: payload.labels,
        // A dataset can opt out of the stack (`stack` in its own group, and
        // `fill: false`) to ride over the bands as a reference line instead of
        // adding to them — the invested line on the Bitcoin page does this.
        datasets: payload.datasets.map((ds) => ({
          label: ds.label,
          data: ds.data,
          borderColor: ds.color,
          backgroundColor: stacked ? ds.color + "cc" : ds.color,
          borderWidth: ds.width || (stacked ? 1 : 2),
          borderDash: ds.dash || [],
          stack: ds.stack,
          // ~570 daily points: markers would be noise, and the bands carry
          // the shape on their own.
          pointRadius: 0,
          pointHoverRadius: 4,
          fill: ds.fill === undefined ? stacked : ds.fill,
          tension: 0.2
        }))
      },
      options: {
        responsive: true,
        aspectRatio: chartAspectRatio(),
        maintainAspectRatio: !isExpanded(this.el),
        interaction: {mode: "index", intersect: false},
        plugins: {
          legend: legend("top"),
          tooltip: {
            callbacks: {
              label: (ctx) => `${ctx.dataset.label}: ${fmt(ctx.parsed.y)}`,
              // Only the filled bands make up the total; an unstacked
              // reference line sits alongside them and must not be added in.
              footer: (items) => {
                const bands = items.filter((i) => i.dataset.fill)
                return stacked && !isPct && bands.length ? `Total: ${fmt(bands.reduce((a, i) => a + i.parsed.y, 0))}` : null
              }
            }
          }
        },
        scales: {
          x: {
            type: "time",
            time: {minUnit: "day", tooltipFormat: "dd/MM/yyyy", displayFormats: {day: "dd MMM", month: "MMM yyyy"}},
            title: {display: true, text: "Date"}
          },
          y: {
            stacked,
            // Stacked areas encode magnitude by area, so the axis has to start
            // at zero or the bottom band is silently clipped.
            beginAtZero: true,
            max: isPct ? 100 : undefined,
            ticks: {callback: (v) => isPct ? `${tick(v)}%` : fmt(v)}
          }
        }
      }
    })
  }
}

Hooks.DcaChart = {
  mounted() {
    resizeOnExpand(this)
    const ctx = this.el.getContext('2d')
    this.chart = new Chart(ctx, {
      type: 'line',
      data: { datasets: [] },
      options: {
        responsive: true,
        aspectRatio: chartAspectRatio(),
        maintainAspectRatio: !isExpanded(this.el),
        interaction: { mode: 'index', intersect: false },
        plugins: {
          legend: legend('top'),
          tooltip: {
            callbacks: {
              label: item => {
                const v = item.parsed.y
                if (item.dataset.label === 'S&P500 (USD)') return `S&P500: $${number(v, 0)}`
                if (item.dataset.label === 'Invested (€)') return `Invested: ${euros(v)}`
                return `${item.dataset.label}: ${euros(v)}`
              }
            }
          }
        },
        scales: {
          x: {
            type: 'time',
            time: { unit: 'month', tooltipFormat: 'dd/MM/yyyy' },
            ticks: { maxTicksLimit: 12 }
          },
          y: {
            position: 'left',
            ticks: { callback: v => euros(v, 0) }
          },
          y1: {
            position: 'right',
            grid: { drawOnChartArea: false },
            ticks: { callback: v => '$' + number(v, 0) }
          },
          y2: {
            display: false
          }
        }
      }
    })

    this.handleEvent("update_dca_chart", ({ labels, baseline, actual, sp500, invested }) => {
      this.chart.data.labels = labels
      this.chart.data.datasets = [
        {
          label: '250 €/week (baseline)',
          data: baseline,
          borderColor: '#94a3b8',
          borderWidth: 2,
          pointRadius: 2,
          fill: false,
          tension: 0.1,
          yAxisID: 'y'
        },
        {
          label: 'With extra DCA',
          data: actual,
          borderColor: '#6366f1',
          borderWidth: 2,
          pointRadius: 2,
          fill: false,
          tension: 0.1,
          yAxisID: 'y'
        },
        {
          label: 'S&P500 (USD)',
          data: sp500,
          borderColor: '#f59e0b',
          borderWidth: 1.5,
          pointRadius: 2,
          fill: false,
          tension: 0.1,
          borderDash: [4, 3],
          yAxisID: 'y1'
        },
        {
          label: 'Invested (€)',
          data: invested,
          borderColor: '#34d399',
          borderWidth: 1.5,
          pointRadius: 3,
          fill: false,
          tension: 0,
          yAxisID: 'y2'
        }
      ]
      this.chart.update()
    })
  }
}

Hooks.DcaBitcoinChart = {
  mounted() {
    resizeOnExpand(this)
    const ctx = this.el.getContext('2d')
    this.chart = new Chart(ctx, {
      type: 'line',
      data: { datasets: [] },
      options: {
        responsive: true,
        aspectRatio: chartAspectRatio(),
        maintainAspectRatio: !isExpanded(this.el),
        interaction: { mode: 'index', intersect: false },
        plugins: {
          legend: legend('top'),
          tooltip: {
            callbacks: {
              label: item => {
                const v = item.parsed.y
                if (item.dataset.label === 'Bitcoin (USD)') return `Bitcoin: $${number(v, 0)}`
                return `${item.dataset.label}: ${euros(v)}`
              }
            }
          }
        },
        scales: {
          x: {
            type: 'time',
            time: { unit: 'month', tooltipFormat: 'dd/MM/yyyy' },
            ticks: { maxTicksLimit: 12 }
          },
          y: {
            position: 'left',
            ticks: { callback: v => euros(v, 0) }
          },
          y1: {
            position: 'right',
            grid: { drawOnChartArea: false },
            ticks: { callback: v => '$' + number(v, 0) }
          }
        }
      }
    })

    this.handleEvent("update_btc_dca_chart", ({ labels, invested, value, btc }) => {
      this.chart.data.labels = labels
      this.chart.data.datasets = [
        {
          label: 'Invested (€)',
          data: invested,
          borderColor: '#94a3b8',
          borderWidth: 2,
          pointRadius: 2,
          fill: false,
          tension: 0.1,
          yAxisID: 'y'
        },
        {
          label: 'Value (€)',
          data: value,
          borderColor: '#6366f1',
          borderWidth: 2,
          pointRadius: 2,
          fill: false,
          tension: 0.1,
          yAxisID: 'y'
        },
        {
          label: 'Bitcoin (USD)',
          data: btc,
          borderColor: '#f59e0b',
          borderWidth: 1.5,
          pointRadius: 2,
          fill: false,
          tension: 0.1,
          borderDash: [4, 3],
          yAxisID: 'y1'
        }
      ]
      this.chart.update()
    })
  }
}

// A dd/mm/yyyy text field over a hidden native date input. The text is what
// the user reads and types; the native input carries the ISO value the form
// submits and provides the calendar popup, which browsers render in their own
// locale but which we only open on demand.
Hooks.SpanishDate = {
  mounted() {
    this.text = this.el.querySelector(".es-date-text")
    this.native = this.el.querySelector(".es-date-native")

    this.el.querySelector(".es-date-btn").addEventListener("click", () => {
      try { this.native.showPicker() } catch (_) { this.native.focus() }
    })

    // A calendar pick already reaches the form's phx-change through the native
    // input; just mirror it into the text field for instant feedback.
    this.native.addEventListener("input", () => this.toText())

    this.text.addEventListener("change", () => this.commit())
    // Stop Enter from implicitly submitting the surrounding form (which would
    // navigate away); commit the typed date instead.
    this.text.addEventListener("keydown", (e) => {
      if (e.key === "Enter") { e.preventDefault(); this.commit() }
    })
  },
  toText() {
    this.text.value = this.native.value ? this.native.value.split("-").reverse().join("/") : ""
  },
  commit() {
    const m = this.text.value.trim().match(/^(\d{1,2})\/(\d{1,2})\/(\d{4})$/)
    if (!m) return this.toText()

    let iso = `${m[3]}-${m[2].padStart(2, "0")}-${m[1].padStart(2, "0")}`
    if (this.native.min && iso < this.native.min) iso = this.native.min
    if (this.native.max && iso > this.native.max) iso = this.native.max
    if (iso === this.native.value) return this.toText()

    this.native.value = iso
    this.native.dispatchEvent(new Event("input", { bubbles: true }))
  }
}

let csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
let liveSocket = new LiveSocket("/live", Socket, {params: {_csrf_token: csrfToken}, hooks: Hooks})
liveSocket.connect()
