// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/tokengate"
import topbar from "../vendor/topbar"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

// Los CSV de /stats los arma el servidor y el navegador no muestra nada hasta
// que llega el primer byte: el botón parecía muerto mientras corrían las
// consultas del período (30d tardaba, y la gente volvía a picarle). Un
// `data-export` en el link basta para que el clic tenga consecuencia visible,
// sin tocar cada plantilla: se marca el link y se le pega un aviso al lado.
// El estado se limpia sólo: la página NO se descarga, así que no hay unload que
// lo borre.
const exportFeedback = {
  pendingClass: "opacity-60 pointer-events-none",
  timeoutMs: 25000,

  start(link) {
    if (link.dataset.exportPending === "true") return
    link.dataset.exportPending = "true"
    link.classList.add(exportFeedback.pendingClass)

    const note = document.createElement("span")
    note.dataset.exportNote = "true"
    note.className = "text-xs text-base-content/60 ml-2"
    note.textContent = link.dataset.exportNoteText || "Generando…"
    link.insertAdjacentElement("afterend", note)

    setTimeout(() => exportFeedback.clear(link), exportFeedback.timeoutMs)
  },

  clear(link) {
    link.dataset.exportPending = "false"
    link.classList.remove(exportFeedback.pendingClass)
    const note = link.nextElementSibling
    if (note && note.dataset.exportNote === "true") note.remove()
  },
}

window.addEventListener("click", e => {
  const link = e.target instanceof Element ? e.target.closest('a[href^="/stats/export"]') : null
  if (link) exportFeedback.start(link)
})

// Drag-and-drop reordering of model_providers within an alias table.
// Native HTML5 DnD on <tr data-id> rows; on drop, pushes the new order so
// the server normalizes priorities 1..N.
const SortableProviders = {
  mounted() {
    this.dragged = null

    this.el.addEventListener("dragstart", e => {
      const row = e.target.closest("tr[data-id]")
      if (!row) return
      this.dragged = row
      e.dataTransfer.effectAllowed = "move"
      try { e.dataTransfer.setData("text/plain", row.dataset.id) } catch (_) {}
      row.classList.add("opacity-40")
    })

    this.el.addEventListener("dragend", () => {
      if (this.dragged) this.dragged.classList.remove("opacity-40")
      this.dragged = null
      this.clearIndicators()
    })

    this.el.addEventListener("dragover", e => {
      if (!this.dragged) return
      e.preventDefault()
      e.dataTransfer.dropEffect = "move"
      const row = e.target.closest("tr[data-id]")
      this.clearIndicators()
      if (!row || row === this.dragged) return
      row.classList.add("bg-primary/10")
    })

    this.el.addEventListener("drop", e => {
      if (!this.dragged) return
      e.preventDefault()
      const row = e.target.closest("tr[data-id]")
      this.clearIndicators()
      if (!row || row === this.dragged) return

      const rect = row.getBoundingClientRect()
      const after = (e.clientY - rect.top) > rect.height / 2
      this.el.insertBefore(this.dragged, after ? row.nextSibling : row)

      const ids = Array.from(this.el.querySelectorAll("tr[data-id]")).map(r => r.dataset.id)
      this.pushEvent("reorder_providers", {model_id: this.el.dataset.modelId, ids})
    })
  },

  clearIndicators() {
    this.el.querySelectorAll("tr[data-id]").forEach(r => r.classList.remove("bg-primary/10"))
  }
}

// Copy text from a target element to the clipboard.
// Usage: <button phx-hook="CopyToClipboard" data-target="element-id">Copiar</button>
const CopyToClipboard = {
  mounted() {
    this.originalText = this.el.textContent
    this.resetTimer = null

    this.el.addEventListener("click", () => {
      const target = document.getElementById(this.el.dataset.target)
      if (!target || !navigator.clipboard?.writeText) return
      const text = target.textContent.trim()
      navigator.clipboard
        .writeText(text)
        .then(() => {
          clearTimeout(this.resetTimer)
          this.el.textContent = "¡Copiado!"
          this.resetTimer = setTimeout(() => {
            this.el.textContent = this.originalText
          }, 1500)
        })
        .catch(() => {})
    })
  }
}

// Provider logos: reveal the generic icon when the logo URL fails to load.
// The server renders the icon ALWAYS (hidden while a logo exists), because a
// 404 never triggers a server-side fallback — before this, a dead logo URL left
// the chip EMPTY instead of showing the icon (qwen-cloud and typesafe both
// shipped URLs that 404'd, and the hole read as "this provider has no logo").
//
// `error` on an <img> does NOT bubble, but it DOES propagate in the CAPTURE
// phase — so a single delegated listener on the document covers every logo on
// every page. Deliberately not a per-element hook: a hook would need a unique
// DOM id per logo (these lists are rendered in :for loops) plus
// phx-update="ignore" everywhere, for a 3-line job.
document.addEventListener(
  "error",
  (e) => {
    const img = e.target
    if (!(img instanceof HTMLImageElement) || !img.hasAttribute("data-logo")) return
    img.hidden = true
    // El icono de fallback es el <span class="hero-…"> hermano (logo_chip lo
    // renderiza SIEMPRE, oculto mientras hay logo). Antes se buscaba sólo
    // ".hero-server-stack": los chips de modelo/lab con icono propio (hero-fire,
    // hero-beaker…) no se revelaban cuando su logo 404'd.
    const icon = img.parentElement?.querySelector("span[class*='hero-']")
    if (icon) icon.classList.remove("hidden")
  },
  true
)

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks, SortableProviders, CopyToClipboard},
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// Preserve scroll position across LiveView patches. Action buttons get focus
// on click, and stream resets replace the focused node — Chrome then loses
// its scroll anchor and jumps to the top. Blurring on capture avoids it.
document.addEventListener("click", (e) => {
  const btn = e.target.closest("button")
  if (btn && (btn.hasAttribute("phx-click") || btn.closest("form[phx-submit]"))) btn.blur()
}, true)

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

