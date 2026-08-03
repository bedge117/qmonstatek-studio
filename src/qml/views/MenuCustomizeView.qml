import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

// Menu Layout — customize the M1's top-level menu order AND the order of items
// inside each folder, mixing built-in (hard-coded) items with installed .m1app
// apps. Items and whole menus can also be HIDDEN. The live menu structure comes
// from the M1 (CMD_MENU_LIST, M1OS 1.1.46+); older firmware falls back to app-only
// placement via APP_LIST.
//
// menu.cfg format (whole file rewritten every save; firmware self-heals a missing
// or corrupt file back to the default order):
//   MENU <key> sort=alpha|alpha-desc|custom [hidden]
//   ITEM  <built-in title>   # visible built-in leaf (reorders in custom mode)
//   APP   <file.m1app>       # visible app
//   HITEM <built-in title>   # hidden built-in leaf (consumed, not shown on device)
//   HAPP  <file.m1app>       # hidden app
//
// Hidden items don't appear in the live CMD_MENU_LIST (the firmware already dropped
// them from the on-device menu), so the editor reconstructs them from menu.cfg and
// shows them greyed with a "Show" toggle. Settings can never be hidden.
Item {
    id: view

    // Canonical top-level categories — keys/labels MUST match the firmware k_cats[].
    readonly property var catDefs: [
        { key: "wifi",      label: "WiFi",      icon: "📶" },
        { key: "bluetooth", label: "Bluetooth", icon: "🔵" },
        { key: "subghz",    label: "Sub-GHz",   icon: "📡" },
        { key: "rfid",      label: "RFID",      icon: "💳" },
        { key: "nfc",       label: "NFC",       icon: "📇" },
        { key: "ir",        label: "Infrared",  icon: "🔦" },
        { key: "gpio",      label: "GPIO",      icon: "🔌" },
        { key: "games",     label: "Games",     icon: "🎮" },
        { key: "apps",      label: "Apps",      icon: "🧩" },
        { key: "tools",     label: "Tools",     icon: "🛠️" },
        { key: "settings",  label: "Settings",  icon: "⚙️" }
    ]

    // layout: [{ key, sort, hidden, items:[{title, type:"builtin"|"app", file, hidden}] }]
    property var    layout: []
    property var    menuData: []          // [{key, items}] from CMD_MENU_LIST (authoritative for VISIBLE items)
    property var    installedApps: []     // [{name,file,category}] from APP_LIST (names hidden apps + fallback)
    property string status: ""
    property bool   menuReady: false      // MENU_LIST responded (or timed out)
    property bool   cfgReady: false       // menu.cfg read (or confirmed missing)
    property bool   appsReady: false      // APP_LIST responded (or errored)
    property bool   appsListOk: false     // APP_LIST loaded cleanly (safe to filter stale apps)
    property bool   usingLiveMenu: false  // true once built from MENU_LIST
    property bool   loading: false
    property string savedCfgText: ""
    property bool   dirty: false
    property var    expandedMenus: ({})

    readonly property string cfgTemp: (typeof selfUpdater !== "undefined")
        ? selfUpdater.tempDir() + "/menu_cfg_dl.txt" : ""

    // ---- helpers ----
    function labelFor(key) {
        for (var i = 0; i < catDefs.length; i++) if (catDefs[i].key === key) return catDefs[i].label
        return key
    }
    function iconFor(key) {
        for (var i = 0; i < catDefs.length; i++) if (catDefs[i].key === key) return catDefs[i].icon
        return "•"
    }
    function tagToKey(cat) {
        var c = (cat || "").toLowerCase()
        for (var i = 0; i < catDefs.length; i++) if (catDefs[i].key === c) return c
        return "apps"
    }
    function cloneLayout() { return JSON.parse(JSON.stringify(view.layout)) }
    function commit(nl) { view.layout = nl; view.dirty = true }
    function isExpanded(key) { return view.expandedMenus[key] === true }
    function toggleExpanded(key) {
        var next = {}
        for (var k in view.expandedMenus) next[k] = view.expandedMenus[k]
        next[key] = !isExpanded(key)
        view.expandedMenus = next
    }
    function appCount(items) {
        var n = 0
        for (var i = 0; i < items.length; i++) if (items[i].type === "app") n++
        return n
    }
    // A hidden app's file → display name (from APP_LIST); falls back to the bare
    // filename so a hidden app is still identifiable if the list hasn't loaded.
    function appNameForFile(file) {
        for (var i = 0; i < view.installedApps.length; i++)
            if (view.installedApps[i].file === file) return view.installedApps[i].name
        return (file || "").replace(/\.m1app$/i, "")
    }
    // Is this .m1app actually present on the SD (per the fresh APP_LIST)?
    function installedHas(file) {
        for (var i = 0; i < view.installedApps.length; i++)
            if (view.installedApps[i].file === file) return true
        return false
    }
    // An app-type layout item that no longer exists on the SD is stale and must be
    // dropped — a deleted app should never linger in the editor. Only enforced when
    // the app list loaded cleanly, so an APP_LIST error can't wipe every app entry.
    // Built-in items always pass (they can't be "uninstalled").
    function itemStillExists(it) {
        if (it.type !== "app") return true
        if (!view.appsListOk) return true
        return view.installedHas(it.file)
    }

    // Parse a whole menu.cfg: per-category sort mode, hidden-menu flags, and the
    // ordered item list (visible ITEM/APP + hidden HITEM/HAPP). The ordered list
    // lets the editor rebuild a hidden category the live menu no longer reports.
    function parseCfg(text) {
        var modes = {}, hiddenCat = {}, itemsByCat = {}
        var cur = null
        var lines = (text || "").split(/\r?\n/)
        for (var i = 0; i < lines.length; i++) {
            var ln = lines[i].trim()
            if (ln.indexOf("MENU ") === 0) {
                var rest = ln.substring(5).trim().split(/\s+/)
                cur = rest[0]
                var sort = "alpha", hid = false
                for (var j = 1; j < rest.length; j++) {
                    if (rest[j].indexOf("sort=") === 0) sort = rest[j].substring(5)
                    if (rest[j] === "hidden") hid = true
                }
                if (sort !== "custom" && sort !== "alpha-desc") sort = "alpha"
                modes[cur] = sort
                if (hid) hiddenCat[cur] = true
                if (!itemsByCat[cur]) itemsByCat[cur] = []
            } else if (cur) {
                if (ln.indexOf("ITEM ") === 0) {
                    var t1 = ln.substring(5).trim()
                    if (t1) itemsByCat[cur].push({ type: "builtin", title: t1, file: "", hidden: false })
                } else if (ln.indexOf("APP ") === 0) {
                    var f1 = ln.substring(4).trim()
                    if (f1) itemsByCat[cur].push({ type: "app", title: view.appNameForFile(f1), file: f1, hidden: false })
                } else if (ln.indexOf("HITEM ") === 0) {
                    var t2 = ln.substring(6).trim()
                    if (t2) itemsByCat[cur].push({ type: "builtin", title: t2, file: "", hidden: true })
                } else if (ln.indexOf("HAPP ") === 0) {
                    var f2 = ln.substring(5).trim()
                    if (f2) itemsByCat[cur].push({ type: "app", title: view.appNameForFile(f2), file: f2, hidden: true })
                }
            }
        }
        return { modes: modes, hiddenCat: hiddenCat, itemsByCat: itemsByCat }
    }

    // ---- load ----
    function load() {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        if (view.loading) return
        view.loading = true
        view.menuReady = false
        view.cfgReady = false
        view.appsReady = false
        view.appsListOk = false
        view.menuData = []
        view.installedApps = []
        view.savedCfgText = ""
        view.status = "Reading live menu from the M1…"
        // MENU_LIST walks the in-memory menu (no SD); safe alongside the cfg read.
        // APP_LIST is always fetched so hidden apps can be shown by name.
        m1device.requestMenuList()
        m1device.requestAppList()
        menuFallbackTimer.restart()
        m1device.downloadFile("0:/System/menu.cfg", view.cfgTemp)
    }

    function tryBuild() {
        if (!view.menuReady || !view.cfgReady || !view.appsReady) return
        var parsed = view.parseCfg(view.savedCfgText)
        var modes = parsed.modes

        if (view.menuData && view.menuData.length > 0) {
            // Authoritative for VISIBLE items; hidden items/menus come from menu.cfg.
            var nl = []
            for (var i = 0; i < view.menuData.length; i++) {
                var md = view.menuData[i]
                var items = []
                for (var k = 0; k < md.items.length; k++) {
                    var it = md.items[k]
                    // Drop an app the live menu still reports but that's no longer on
                    // the SD (e.g. just uninstalled; the device menu hasn't rebuilt yet).
                    if (!view.itemStillExists(it)) continue
                    items.push({ title: it.title, type: it.type, file: it.file, hidden: false })
                }
                // Append this category's hidden items (reconstructed from cfg).
                view.appendHidden(items, parsed.itemsByCat[md.key])
                var sort = modes[md.key]
                if (sort !== "custom" && sort !== "alpha-desc") sort = "alpha"
                nl.push({ key: md.key, sort: sort, hidden: !!parsed.hiddenCat[md.key], items: items })
            }
            // Categories the live menu didn't report are hidden (or unknown): the
            // firmware dropped them from the on-device menu, so rebuild them wholly
            // from cfg so the user can still see and un-hide them.
            for (var d = 0; d < catDefs.length; d++) {
                var key = catDefs[d].key
                var have = false
                for (var n = 0; n < nl.length; n++) if (nl[n].key === key) { have = true; break }
                if (have) continue
                nl.push({
                    key: key,
                    sort: (modes[key] === "custom" || modes[key] === "alpha-desc") ? modes[key] : "alpha",
                    hidden: !!parsed.hiddenCat[key],
                    items: view.reconstructItems(parsed.itemsByCat[key])
                })
            }
            view.layout = nl
            view.usingLiveMenu = true
            view.status = "Live menu loaded — reorder, hide, or show built-in items and apps."
        } else {
            // Fallback (firmware without MENU_LIST): app-only placement.
            view.buildAppsOnly(parsed)
            view.usingLiveMenu = false
            view.status = "Apps loaded. Update firmware (1.1.46+) to also reorder/hide built-in items."
        }
        view.dirty = false
        view.loading = false
    }

    // Turn cfg item records into layout items (used to rebuild a hidden category).
    function reconstructItems(cfgItems) {
        var out = []
        if (!cfgItems) return out
        for (var i = 0; i < cfgItems.length; i++) {
            var c = cfgItems[i]
            if (!view.itemStillExists(c)) continue   // stale app line — skip
            out.push({ title: c.title, type: c.type, file: c.file, hidden: !!c.hidden })
        }
        return out
    }

    // Append the hidden items from cfg for a category to its visible-item list,
    // skipping any already present (matched by file for apps, title for built-ins).
    function appendHidden(items, cfgItems) {
        if (!cfgItems) return
        for (var i = 0; i < cfgItems.length; i++) {
            var c = cfgItems[i]
            if (!c.hidden) continue
            if (!view.itemStillExists(c)) continue   // hidden app that's been deleted — skip
            var dup = false
            for (var j = 0; j < items.length; j++) {
                if (c.type === "app" ? (items[j].type === "app" && items[j].file === c.file)
                                     : (items[j].type === "builtin" && items[j].title === c.title)) {
                    dup = true; break
                }
            }
            if (!dup) items.push({ title: c.title, type: c.type, file: c.file, hidden: true })
        }
    }

    // Fallback model when the M1 can't report built-ins: each installed app becomes
    // an item, placed in its manifest-tag folder, ordered A-Z. Hidden state still
    // round-trips through cfg.
    function buildAppsOnly(parsed) {
        var modes = parsed.modes
        var nl = []
        for (var d = 0; d < catDefs.length; d++)
            nl.push({ key: catDefs[d].key, sort: modes[catDefs[d].key] || "alpha",
                      hidden: !!parsed.hiddenCat[catDefs[d].key], items: [] })
        for (var m = 0; m < view.installedApps.length; m++) {
            var app = view.installedApps[m]
            var destKey = view.tagToKey(app.category)
            for (var n = 0; n < nl.length; n++) if (nl[n].key === destKey) {
                nl[n].items.push({ title: app.name, type: "app", file: app.file, hidden: false })
                break
            }
        }
        for (var s = 0; s < nl.length; s++) {
            // Apply hidden flags from cfg, then sort.
            var byCat = parsed.itemsByCat[nl[s].key]
            if (byCat) for (var b = 0; b < byCat.length; b++) if (byCat[b].hidden) {
                var found = false
                for (var x = 0; x < nl[s].items.length; x++)
                    if (nl[s].items[x].type === "app" && nl[s].items[x].file === byCat[b].file) {
                        nl[s].items[x].hidden = true; found = true; break
                    }
                if (!found) nl[s].items.push({ title: byCat[b].title, type: "app", file: byCat[b].file, hidden: true })
            }
            view.sortItems(nl[s].items, nl[s].sort)
        }
        view.layout = nl
    }

    // ---- mutations ----
    function moveCat(i, dir) {
        var j = i + dir
        if (j < 0 || j >= view.layout.length) return
        var nl = cloneLayout()
        var t = nl[i]; nl[i] = nl[j]; nl[j] = t
        commit(nl)
    }
    function setSort(i, mode) {
        var nl = cloneLayout()
        nl[i].sort = mode
        if (mode !== "custom") view.sortItems(nl[i].items, mode)
        commit(nl)
    }
    // Alpha mode mirrors the firmware: built-ins keep their order first, then apps A-Z/Z-A.
    function sortItems(items, sort) {
        if (sort !== "alpha" && sort !== "alpha-desc") return
        var desc = sort === "alpha-desc"
        var builtins = [], apps = []
        for (var i = 0; i < items.length; i++)
            (items[i].type === "app" ? apps : builtins).push(items[i])
        apps.sort(function(a, b) {
            var cmp = a.title === b.title ? (a.file < b.file ? -1 : (a.file > b.file ? 1 : 0))
                                          : (a.title < b.title ? -1 : 1)
            return desc ? -cmp : cmp
        })
        var merged = builtins.concat(apps)
        items.length = 0
        for (var k = 0; k < merged.length; k++) items.push(merged[k])
    }
    function toggleAlphabetical(i) {
        var nl = cloneLayout()
        nl[i].sort = nl[i].sort === "alpha" ? "alpha-desc" : "alpha"
        view.sortItems(nl[i].items, nl[i].sort)
        commit(nl)
    }
    function moveItem(ci, ii, dir) {
        var jj = ii + dir
        if (jj < 0 || jj >= view.layout[ci].items.length) return
        var nl = cloneLayout()
        var t = nl[ci].items[ii]; nl[ci].items[ii] = nl[ci].items[jj]; nl[ci].items[jj] = t
        nl[ci].sort = "custom"   // manual reorder implies custom order
        commit(nl)
    }
    // Only apps can move folders; a built-in belongs to its firmware folder.
    function moveItemToCat(ci, ii, destKey) {
        if (view.layout[ci].key === destKey) return
        if (view.layout[ci].items[ii].type !== "app") return
        var nl = cloneLayout()
        var it = nl[ci].items.splice(ii, 1)[0]
        for (var n = 0; n < nl.length; n++) if (nl[n].key === destKey) { nl[n].items.push(it); break }
        commit(nl)
    }
    // Hide/show a whole top-level menu. Settings can never be hidden.
    function toggleHideCat(i) {
        if (view.layout[i].key === "settings") return
        var nl = cloneLayout()
        nl[i].hidden = !nl[i].hidden
        commit(nl)
    }
    // Hide/show a single item within a folder.
    function toggleHideItem(ci, ii) {
        var nl = cloneLayout()
        nl[ci].items[ii].hidden = !nl[ci].items[ii].hidden
        commit(nl)
    }
    function resetDefault() {
        // Empty cfg = firmware default order; reload the live menu, then mark dirty.
        view.savedCfgText = ""
        view.cfgReady = true
        view.tryBuild()
        view.dirty = true
    }

    // ---- save ----
    function generateCfg() {
        var out = "# M1OS menu layout — generated by qMonstatek Studio\n"
        for (var i = 0; i < view.layout.length; i++) {
            var c = view.layout[i]
            out += "MENU " + c.key + " sort=" + c.sort + (c.hidden ? " hidden" : "") + "\n"
            for (var k = 0; k < c.items.length; k++) {
                var it = c.items[k]
                if (it.hidden) out += (it.type === "app" ? "HAPP " + it.file : "HITEM " + it.title) + "\n"
                else           out += (it.type === "app" ? "APP "  + it.file : "ITEM "  + it.title) + "\n"
            }
        }
        return out
    }
    function save() {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        view.status = "Saving menu layout…"
        m1device.writeMenuConfig(generateCfg())
    }

    Timer {
        id: menuFallbackTimer
        interval: 3000
        repeat: false
        // No MENU_LIST response in time → old firmware. The app list is already on
        // its way (requested in load()); just mark the live menu as unavailable.
        onTriggered: {
            if (view.menuReady) return
            view.menuReady = true
            view.tryBuild()
        }
    }

    Connections {
        target: m1device
        function onMenuListReceived(cats) {
            if (!view.loading) return
            menuFallbackTimer.stop()
            view.menuData = cats
            view.menuReady = true
            view.tryBuild()
        }
        function onAppListReceived(apps) {
            if (!view.loading) return
            view.installedApps = apps
            view.appsReady = true
            view.appsListOk = true   // clean list -> safe to drop stale app entries
            view.tryBuild()
        }
        function onAppListError(message) {
            if (!view.loading) return
            view.appsReady = true    // proceed without app names
            view.appsListOk = false  // couldn't verify -> don't filter anything out
            view.tryBuild()
        }
        function onFileDownloadComplete(localPath) {
            if (localPath !== view.cfgTemp) return
            view.savedCfgText = selfUpdater.readLocalText(view.cfgTemp)
            view.cfgReady = true
            view.tryBuild()
        }
        function onFileDownloadMissing(localPath) {
            if (localPath !== view.cfgTemp) return
            view.savedCfgText = ""
            view.cfgReady = true
            view.tryBuild()
        }
        function onFileOperationError(message) {
            if (!view.cfgReady) {
                // A missing config is normal; other read errors leave sort=default.
                view.savedCfgText = ""
                view.cfgReady = true
                view.tryBuild()
            }
        }
        function onMenuConfigSaved() {
            view.dirty = false
            view.status = "✓ Menu layout saved. It refreshes when the M1 is at Main Menu."
        }
    }

    onVisibleChanged: if (visible && m1device.connected && view.layout.length === 0) load()
    Component.onCompleted: if (visible && m1device.connected) load()

    // ---- UI ----
    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 24
        spacing: 12

        Label { text: "Menu Layout"; font.pixelSize: 24; font.bold: true }

        Label {
            text: "Reorder the M1's top-level menus and the items inside each folder, and hide the ones " +
                  "you don't use. Items marked ⚙ are built-in (hard-coded) features; 🧩 are installed apps. " +
                  "Hidden items and menus stay off the device until you Show them again — Settings can't be hidden. " +
                  "Moving an item switches its folder to Custom order. Apps can also move to another folder; " +
                  "built-ins stay in theirs. A–Z/Z–A sorts a folder's apps (built-ins keep their order). " +
                  "Changes save to the SD card and refresh when the M1 returns to Main Menu."
            wrapMode: Text.WordWrap
            Layout.fillWidth: true
            font.pixelSize: 12
            color: Material.hintTextColor
        }

        RowLayout {
            spacing: 12
            Button {
                text: view.loading ? "Loading…" : "Reload"
                enabled: m1device.connected && !view.loading
                onClicked: view.load()
            }
            Button {
                text: "Reset to Default"
                enabled: m1device.connected && view.layout.length > 0
                onClicked: view.resetDefault()
            }
            Item { Layout.fillWidth: true }
            Button {
                text: view.dirty ? "Save Layout •" : "Save Layout"
                highlighted: true
                enabled: m1device.connected && view.layout.length > 0
                onClicked: view.save()
            }
        }

        Label {
            text: view.status
            color: Material.hintTextColor
            font.pixelSize: 12
            Layout.fillWidth: true
            elide: Text.ElideRight
        }

        Label {
            visible: !m1device.connected
            text: "Connect your M1 to edit its menu layout."
            color: Material.hintTextColor
            Layout.fillWidth: true
        }

        ScrollView {
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true

            ColumnLayout {
                width: parent.width
                spacing: 8

                Repeater {
                    model: view.layout
                    delegate: Pane {
                        id: catPane
                        required property int index
                        required property var modelData
                        readonly property bool isSettings: catPane.modelData.key === "settings"
                        readonly property bool catHidden: catPane.modelData.hidden === true
                        Layout.fillWidth: true
                        Material.elevation: 0
                        padding: 12
                        background: Rectangle {
                            radius: 10
                            color: Material.theme === Material.Dark ? Qt.lighter(Material.backgroundColor, 1.3)
                                                                    : Qt.darker(Material.backgroundColor, 1.03)
                            border.width: 1
                            border.color: catPane.catHidden
                                          ? Qt.rgba(Material.color(Material.Red).r, Material.color(Material.Red).g, Material.color(Material.Red).b, 0.35)
                                          : (Material.theme === Material.Dark ? Qt.rgba(1,1,1,0.08) : Qt.rgba(0,0,0,0.10))
                        }

                        ColumnLayout {
                            anchors.fill: parent
                            spacing: 6

                            // Category header
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: 8

                                RowLayout {
                                    spacing: 2
                                    Label { text: "Menu:"; font.pixelSize: 11; color: Material.hintTextColor }
                                    Button {
                                        text: "↑"; font.pixelSize: 14; padding: 4
                                        implicitWidth: 30; implicitHeight: 28
                                        enabled: catPane.index > 0
                                        onClicked: view.moveCat(catPane.index, -1)
                                        ToolTip.visible: hovered; ToolTip.delay: 300
                                        ToolTip.text: "Move this top-level menu up"
                                    }
                                    Button {
                                        text: "↓"; font.pixelSize: 14; padding: 4
                                        implicitWidth: 30; implicitHeight: 28
                                        enabled: catPane.index < view.layout.length - 1
                                        onClicked: view.moveCat(catPane.index, 1)
                                        ToolTip.visible: hovered; ToolTip.delay: 300
                                        ToolTip.text: "Move this top-level menu down"
                                    }
                                }

                                Label {
                                    text: view.iconFor(catPane.modelData.key); font.pixelSize: 18
                                    opacity: catPane.catHidden ? 0.5 : 1.0
                                }
                                Label {
                                    text: view.labelFor(catPane.modelData.key)
                                    font.bold: true; font.pixelSize: 15
                                    opacity: catPane.catHidden ? 0.5 : 1.0
                                }
                                // "Hidden" badge on a hidden top-level menu.
                                Rectangle {
                                    visible: catPane.catHidden
                                    radius: 4
                                    color: Qt.rgba(Material.color(Material.Red).r, Material.color(Material.Red).g, Material.color(Material.Red).b, 0.18)
                                    implicitWidth: hidLbl.implicitWidth + 12
                                    implicitHeight: hidLbl.implicitHeight + 4
                                    Label { id: hidLbl; anchors.centerIn: parent; text: "hidden"; font.pixelSize: 10; color: Material.color(Material.Red) }
                                }
                                Rectangle {
                                    visible: catPane.modelData.items.length > 0
                                    radius: 4
                                    color: Qt.rgba(Material.accent.r, Material.accent.g, Material.accent.b, 0.18)
                                    implicitWidth: cntLbl.implicitWidth + 12
                                    implicitHeight: cntLbl.implicitHeight + 4
                                    Label {
                                        id: cntLbl; anchors.centerIn: parent
                                        text: catPane.modelData.items.length + " item" + (catPane.modelData.items.length === 1 ? "" : "s")
                                        font.pixelSize: 10; color: Material.accent
                                    }
                                }
                                Button {
                                    text: view.isExpanded(catPane.modelData.key) ? "Collapse" : "Expand"
                                    font.pixelSize: 11; padding: 5
                                    onClicked: view.toggleExpanded(catPane.modelData.key)
                                }

                                Item { Layout.fillWidth: true }

                                // Hide/Show the whole menu (never for Settings).
                                Button {
                                    visible: !catPane.isSettings
                                    text: catPane.catHidden ? "Show" : "Hide"
                                    font.pixelSize: 11; padding: 5
                                    flat: !catPane.catHidden
                                    highlighted: catPane.catHidden
                                    Material.foreground: catPane.catHidden ? undefined : Material.color(Material.Red)
                                    onClicked: view.toggleHideCat(catPane.index)
                                    ToolTip.visible: hovered; ToolTip.delay: 300
                                    ToolTip.text: catPane.catHidden ? "Show this menu on the device again"
                                                                    : "Hide this whole menu from the device"
                                }

                                RowLayout {
                                    id: sortRow
                                    // A–Z/Z–A sorts the folder's APPS; built-ins keep their own order.
                                    // Only meaningful when there are ≥2 apps to sort, so hide it on
                                    // all-built-in folders (e.g. IR) where it would look broken.
                                    readonly property bool hasApps: view.appCount(catPane.modelData.items) > 1
                                    visible: catPane.modelData.items.length > 1
                                    spacing: 4
                                    Label { text: "Order:"; font.pixelSize: 11; color: Material.hintTextColor }
                                    Button {
                                        visible: sortRow.hasApps
                                        text: catPane.modelData.sort === "alpha-desc" ? "Z–A" : "A–Z"
                                        font.pixelSize: 11; padding: 5
                                        flat: catPane.modelData.sort === "custom"
                                        highlighted: catPane.modelData.sort !== "custom"
                                        onClicked: view.toggleAlphabetical(catPane.index)
                                        ToolTip.visible: hovered; ToolTip.delay: 300
                                        ToolTip.text: "Sort this folder's apps A–Z (built-ins keep their order); click again for Z–A"
                                    }
                                    Button {
                                        text: "Custom"; font.pixelSize: 11; padding: 5
                                        flat: catPane.modelData.sort !== "custom"
                                        highlighted: catPane.modelData.sort === "custom"
                                        onClicked: view.setSort(catPane.index, "custom")
                                    }
                                }
                            }

                            // Items within this category (built-ins + apps)
                            Repeater {
                                model: catPane.modelData.items
                                delegate: RowLayout {
                                    id: itemRow
                                    required property int index
                                    required property var modelData
                                    readonly property bool isApp: itemRow.modelData.type === "app"
                                    readonly property bool itemHidden: itemRow.modelData.hidden === true
                                    visible: view.isExpanded(catPane.modelData.key)
                                    Layout.fillWidth: true
                                    Layout.leftMargin: 34
                                    spacing: 6

                                    // Hard-coded vs app indicator
                                    Rectangle {
                                        radius: 4
                                        opacity: itemRow.itemHidden ? 0.5 : 1.0
                                        color: itemRow.isApp ? Qt.rgba(Material.accent.r, Material.accent.g, Material.accent.b, 0.16)
                                                             : Qt.rgba(Material.foreground.r, Material.foreground.g, Material.foreground.b, 0.10)
                                        implicitWidth: kindLbl.implicitWidth + 10
                                        implicitHeight: kindLbl.implicitHeight + 4
                                        Label {
                                            id: kindLbl; anchors.centerIn: parent
                                            text: itemRow.isApp ? "🧩 app" : "⚙ built-in"
                                            font.pixelSize: 9
                                            color: itemRow.isApp ? Material.accent : Material.hintTextColor
                                        }
                                    }
                                    Label {
                                        text: itemRow.modelData.title
                                        font.pixelSize: 13
                                        font.strikeout: itemRow.itemHidden
                                        opacity: itemRow.itemHidden ? 0.5 : 1.0
                                        Layout.fillWidth: true
                                        elide: Text.ElideRight
                                    }
                                    // "hidden" tag on a hidden item.
                                    Rectangle {
                                        visible: itemRow.itemHidden
                                        radius: 4
                                        color: Qt.rgba(Material.color(Material.Red).r, Material.color(Material.Red).g, Material.color(Material.Red).b, 0.18)
                                        implicitWidth: itemHidLbl.implicitWidth + 10
                                        implicitHeight: itemHidLbl.implicitHeight + 4
                                        Label { id: itemHidLbl; anchors.centerIn: parent; text: "hidden"; font.pixelSize: 9; color: Material.color(Material.Red) }
                                    }
                                    Button {
                                        visible: catPane.modelData.items.length > 1 && !itemRow.itemHidden
                                        text: "↑"; font.pixelSize: 13; padding: 3
                                        implicitWidth: 28; implicitHeight: 26
                                        enabled: itemRow.index > 0
                                        onClicked: view.moveItem(catPane.index, itemRow.index, -1)
                                        ToolTip.visible: hovered; ToolTip.delay: 300
                                        ToolTip.text: "Move up (switches folder to Custom order)"
                                    }
                                    Button {
                                        visible: catPane.modelData.items.length > 1 && !itemRow.itemHidden
                                        text: "↓"; font.pixelSize: 13; padding: 3
                                        implicitWidth: 28; implicitHeight: 26
                                        enabled: itemRow.index < catPane.modelData.items.length - 1
                                        onClicked: view.moveItem(catPane.index, itemRow.index, 1)
                                        ToolTip.visible: hovered; ToolTip.delay: 300
                                        ToolTip.text: "Move down (switches folder to Custom order)"
                                    }
                                    // Apps can move folders; built-ins cannot.
                                    Button {
                                        visible: itemRow.isApp && !itemRow.itemHidden
                                        text: "Move ▾"; font.pixelSize: 10; padding: 5
                                        onClicked: moveMenu.open()
                                        Menu {
                                            id: moveMenu
                                            Repeater {
                                                model: view.catDefs
                                                delegate: MenuItem {
                                                    required property var modelData
                                                    text: modelData.icon + "  " + modelData.label
                                                    enabled: modelData.key !== catPane.modelData.key
                                                    onTriggered: view.moveItemToCat(catPane.index, itemRow.index, modelData.key)
                                                }
                                            }
                                        }
                                    }
                                    // Hide/Show this individual item.
                                    Button {
                                        text: itemRow.itemHidden ? "Show" : "Hide"
                                        font.pixelSize: 10; padding: 5
                                        flat: !itemRow.itemHidden
                                        highlighted: itemRow.itemHidden
                                        Material.foreground: itemRow.itemHidden ? undefined : Material.color(Material.Red)
                                        onClicked: view.toggleHideItem(catPane.index, itemRow.index)
                                        ToolTip.visible: hovered; ToolTip.delay: 300
                                        ToolTip.text: itemRow.itemHidden ? "Show this item on the device again"
                                                                         : "Hide this item from the device"
                                    }
                                }
                            }

                            Label {
                                visible: view.isExpanded(catPane.modelData.key) && catPane.modelData.items.length === 0
                                Layout.leftMargin: 34
                                text: "No items in this folder."
                                font.pixelSize: 11; color: Material.hintTextColor
                            }
                        }
                    }
                }
            }
        }
    }
}
