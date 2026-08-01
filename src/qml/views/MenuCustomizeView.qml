import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

// Menu Layout — customize the M1's top-level menu order and where each installed
// .m1app app lives. Reads the installed apps (APP_LIST) + the current
// 0:/System/menu.cfg, reconciles them, and rewrites the whole menu.cfg on Save.
//
// menu.cfg format (whole file rewritten every save; firmware self-heals a missing
// or corrupt file back to the default legacy order):
//   MENU <key> sort=alpha|alpha-desc|custom
//   APP <file.m1app>          # placement = which MENU block; order = line order if custom
Item {
    id: view

    // Canonical top-level categories — keys/labels MUST match the firmware k_cats[]
    // table in m1_menu.c. Order here is the default legacy order.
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

    // layout: ordered array of { key, sort, apps:[{name,file}] } — the editable model.
    property var    layout: []
    property var    installedApps: []     // [{name,file,category}] from APP_LIST
    property string status: ""
    property bool   loadingApps: false
    property bool   loadingCfg: false
    property string savedCfgText: ""      // raw menu.cfg read back (may be empty)
    property bool   dirty: false
    property var    expandedMenus: ({})    // folders are collapsed until opened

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
        return "apps"   // untagged / unknown -> Apps folder (matches firmware)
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

    // Parse a menu.cfg into [{key, sort, files:[...]}] preserving order.
    function parseCfg(text) {
        var res = []
        var cur = null
        var lines = text.split(/\r?\n/)
        for (var i = 0; i < lines.length; i++) {
            var ln = lines[i].trim()
            if (ln.length === 0 || ln.charAt(0) === "#") continue
            if (ln.indexOf("MENU ") === 0) {
                var rest = ln.substring(5).trim().split(/\s+/)
                var key = rest[0]
                var sort = "alpha"
                for (var j = 1; j < rest.length; j++)
                    if (rest[j].indexOf("sort=") === 0) sort = rest[j].substring(5)
                if (sort !== "custom" && sort !== "alpha-desc") sort = "alpha"
                cur = { key: key, sort: sort, files: [] }
                res.push(cur)
            } else if (ln.indexOf("APP ") === 0 && cur) {
                cur.files.push(ln.substring(4).trim())
            }
        }
        return res
    }

    // Build the editable layout by reconciling installed apps with a parsed cfg
    // (parsed may be null -> pure default). Guarantees: every category present in
    // catDefs order (missing ones appended), every installed app placed exactly
    // once (its cfg placement if any, else its manifest-tag folder), no APP line
    // for an uninstalled app.
    function reconcile(parsed) {
        // filename -> app object (installed only)
        var byFile = {}
        for (var i = 0; i < view.installedApps.length; i++) {
            var a = view.installedApps[i]
            byFile[a.file] = a
        }
        var placed = {}   // filename -> true once assigned

        // Start every category empty, in cfg order first, then any remaining defaults.
        var order = []
        if (parsed) for (var p = 0; p < parsed.length; p++) {
            var k = parsed[p].key
            if (view.labelFor(k) !== k && order.indexOf(k) < 0) order.push(k) // known key only
        }
        for (var d = 0; d < catDefs.length; d++)
            if (order.indexOf(catDefs[d].key) < 0) order.push(catDefs[d].key)

        var sortByKey = {}
        if (parsed) for (var q = 0; q < parsed.length; q++) sortByKey[parsed[q].key] = parsed[q].sort

        var nl = []
        for (var o = 0; o < order.length; o++) {
            var key = order[o]
            var apps = []
            // honor cfg APP placement/order for installed apps
            if (parsed) {
                for (var pp = 0; pp < parsed.length; pp++) {
                    if (parsed[pp].key !== key) continue
                    for (var f = 0; f < parsed[pp].files.length; f++) {
                        var fn = parsed[pp].files[f]
                        if (byFile[fn] && !placed[fn]) {
                            apps.push({ name: byFile[fn].name, file: fn })
                            placed[fn] = true
                        }
                    }
                }
            }
            var sort = sortByKey[key]
            if (sort !== "custom" && sort !== "alpha-desc") sort = "alpha"
            nl.push({ key: key, sort: sort, apps: apps })
        }

        // Any installed app not placed by cfg -> its manifest-tag folder (appended).
        for (var m = 0; m < view.installedApps.length; m++) {
            var app = view.installedApps[m]
            if (placed[app.file]) continue
            var destKey = view.tagToKey(app.category)
            for (var n = 0; n < nl.length; n++) if (nl[n].key === destKey) {
                nl[n].apps.push({ name: app.name, file: app.file })
                placed[app.file] = true
                break
            }
        }

        // Alpha modes are runtime sorts, not just metadata. Mirror that sort in
        // Studio so the saved layout and the preview cannot disagree.
        for (var s = 0; s < nl.length; s++) {
            if (nl[s].sort === "alpha" || nl[s].sort === "alpha-desc")
                sortAppsByName(nl[s].apps, nl[s].sort === "alpha-desc")
        }

        view.layout = nl
        view.dirty = false
        view.status = view.installedApps.length + " app(s) installed" +
                      (parsed ? "  •  loaded saved layout" : "  •  default layout")
    }

    // ---- load: fetch installed apps + current menu.cfg, then reconcile ----
    function load() {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        // Component.onCompleted and onVisibleChanged can both fire while this view
        // is first being constructed. They describe the same load, not two user
        // requests, so retain the in-flight operation instead of sending APP_LIST
        // twice and discarding its eventual response.
        if (view.loadingApps || view.loadingCfg) return
        view.status = "Loading installed apps…"
        view.loadingApps = true
        view.loadingCfg = false
        view.savedCfgText = ""
        // APP_LIST scans every installed app on the SD card. Do not overlap it
        // with FILE_READ: older firmware ran both in the USB receive context,
        // which could wedge the M1 while opening this view.
        m1device.requestAppList()
    }
    function maybeReconcile() {
        if (view.loadingApps || view.loadingCfg) return
        var parsed = null
        if (view.savedCfgText && view.savedCfgText.length > 0)
            parsed = view.parseCfg(view.savedCfgText)
        if (parsed && parsed.length === 0)
            parsed = null  // malformed config: use the firmware's safe default
        view.reconcile(parsed)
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
        commit(nl)
    }
    function sortAppsByName(apps, descending) {
        // Match the firmware's strcmp() ordering for the ASCII app names used
        // in manifests. Filename is a stable tie-breaker for duplicate names.
        apps.sort(function(a, b) {
            var cmp = a.name === b.name ? (a.file < b.file ? -1 : (a.file > b.file ? 1 : 0))
                                        : (a.name < b.name ? -1 : 1)
            return descending ? -cmp : cmp
        })
    }
    function toggleAlphabetical(i) {
        var nl = cloneLayout()
        var descending = nl[i].sort === "alpha"
        nl[i].sort = descending ? "alpha-desc" : "alpha"
        sortAppsByName(nl[i].apps, descending)
        commit(nl)
    }
    function moveApp(ci, ai, dir) {
        var aj = ai + dir
        if (aj < 0 || aj >= view.layout[ci].apps.length) return
        var nl = cloneLayout()
        var t = nl[ci].apps[ai]; nl[ci].apps[ai] = nl[ci].apps[aj]; nl[ci].apps[aj] = t
        nl[ci].sort = "custom"   // manual reorder implies custom order
        commit(nl)
    }
    function moveAppToCat(ci, ai, destKey) {
        if (view.layout[ci].key === destKey) return
        var nl = cloneLayout()
        var app = nl[ci].apps.splice(ai, 1)[0]
        for (var n = 0; n < nl.length; n++) if (nl[n].key === destKey) { nl[n].apps.push(app); break }
        commit(nl)
    }
    function resetDefault() {
        view.savedCfgText = ""
        view.reconcile(null)
        view.dirty = true    // reset is a change to be saved
    }

    // ---- save: generate whole menu.cfg and upload ----
    function generateCfg() {
        var out = "# M1OS menu layout — generated by qMonstatek Studio\n"
        for (var i = 0; i < view.layout.length; i++) {
            var c = view.layout[i]
            out += "MENU " + c.key + " sort=" + c.sort + "\n"
            for (var a = 0; a < c.apps.length; a++)
                out += "APP " + c.apps[a].file + "\n"
        }
        return out
    }
    function save() {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        view.status = "Saving menu layout…"
        m1device.writeMenuConfig(generateCfg())
    }

    Connections {
        target: m1device
        function onAppListReceived(apps) {
            if (!view.loadingApps) return
            view.installedApps = apps
            view.loadingApps = false
            // Read the saved layout only after the SD-heavy app scan completes.
            view.loadingCfg = true
            view.status = "Reading saved menu layout…"
            m1device.downloadFile("0:/System/menu.cfg", view.cfgTemp)
        }
        function onAppListError(message) {
            if (!view.loadingApps) return
            view.loadingApps = false
            view.loadingCfg = false
            view.status = "Unable to load installed apps: " + message
        }
        function onFileDownloadComplete(localPath) {
            if (!view.loadingCfg) return
            if (localPath === view.cfgTemp) {
                view.savedCfgText = selfUpdater.readLocalText(view.cfgTemp)
                view.loadingCfg = false
                view.maybeReconcile()
            }
        }
        function onFileOperationError(message) {
            // Only a missing config is a valid reason to use the default layout.
            // Other read errors (for example an unavailable SD card) must remain
            // visible instead of silently overwriting the user's configuration.
            if (view.loadingCfg) {
                view.loadingCfg = false
                view.status = "Unable to read saved menu layout: " + message
            } else {
                view.status = "Error: " + message
            }
        }
        function onFileDownloadMissing(localPath) {
            if (!view.loadingCfg || localPath !== view.cfgTemp) return
            view.loadingCfg = false
            view.savedCfgText = ""
            view.maybeReconcile()
        }
        function onMenuConfigSaved() {
            view.dirty = false
            view.status = "✓ Menu layout saved. It refreshes when the M1 is at Main Menu."
        }
    }

    // Reload whenever this view becomes visible with a live device.
    onVisibleChanged: if (visible && m1device.connected && view.layout.length === 0) load()
    // StackLayout constructs every page at startup.  Do not start an SD scan
    // from this hidden page: File Manager and Menu Layout must not compete for
    // the M1's one serialized SD/RPC worker.
    Component.onCompleted: if (visible && m1device.connected) load()

    // ---- UI ----
    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 24
        spacing: 12

        Label { text: "Menu Layout"; font.pixelSize: 24; font.bold: true }

        Label {
            text: "Reorder the M1's top-level menus and choose which folder each installed app lives in. " +
                  "Expand a folder to see its apps. " +
                  "Use the Menu ↑↓ buttons to reorder top-level menus. Moving an app with App ↑↓ automatically " +
                  "switches that menu to Custom order. Changes save to " +
                  "the SD card and refresh when the M1 returns to Main Menu."
            wrapMode: Text.WordWrap
            Layout.fillWidth: true
            font.pixelSize: 12
            color: Material.hintTextColor
        }

        RowLayout {
            spacing: 12
            Button {
                text: (view.loadingApps || view.loadingCfg) ? "Loading…" : "Reload"
                enabled: m1device.connected && !view.loadingApps && !view.loadingCfg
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
                        readonly property bool isApps: true   // all cats can hold apps
                        Layout.fillWidth: true
                        Material.elevation: 0
                        padding: 12
                        background: Rectangle {
                            radius: 10
                            color: Material.theme === Material.Dark ? Qt.lighter(Material.backgroundColor, 1.3)
                                                                    : Qt.darker(Material.backgroundColor, 1.03)
                            border.width: 1
                            border.color: Material.theme === Material.Dark ? Qt.rgba(1,1,1,0.08) : Qt.rgba(0,0,0,0.10)
                        }

                        ColumnLayout {
                            anchors.fill: parent
                            spacing: 6

                            // Category header row
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: 8

                                // Top-level menu ordering. These used to be tiny, unlabeled
                                // stacked arrows that were easy to mistake for decoration.
                                RowLayout {
                                    spacing: 2
                                    Label { text: "Menu:"; font.pixelSize: 11; color: Material.hintTextColor }
                                    Button {
                                        text: "↑"; font.pixelSize: 14; padding: 4
                                        implicitWidth: 30; implicitHeight: 28
                                        enabled: catPane.index > 0
                                        onClicked: view.moveCat(catPane.index, -1)
                                        ToolTip.visible: hovered
                                        ToolTip.delay: 300
                                        ToolTip.text: "Move this top-level menu up"
                                    }
                                    Button {
                                        text: "↓"; font.pixelSize: 14; padding: 4
                                        implicitWidth: 30; implicitHeight: 28
                                        enabled: catPane.index < view.layout.length - 1
                                        onClicked: view.moveCat(catPane.index, 1)
                                        ToolTip.visible: hovered
                                        ToolTip.delay: 300
                                        ToolTip.text: "Move this top-level menu down"
                                    }
                                }

                                Label { text: view.iconFor(catPane.modelData.key); font.pixelSize: 18 }
                                Label {
                                    text: view.labelFor(catPane.modelData.key)
                                    font.bold: true; font.pixelSize: 15
                                }
                                Rectangle {
                                    visible: catPane.modelData.apps.length > 0
                                    radius: 4
                                    color: Qt.rgba(Material.accent.r, Material.accent.g, Material.accent.b, 0.18)
                                    implicitWidth: cntLbl.implicitWidth + 12
                                    implicitHeight: cntLbl.implicitHeight + 4
                                    Label {
                                        id: cntLbl; anchors.centerIn: parent
                                        text: catPane.modelData.apps.length + " app" + (catPane.modelData.apps.length === 1 ? "" : "s")
                                        font.pixelSize: 10; color: Material.accent
                                    }
                                }
                                Button {
                                    text: view.isExpanded(catPane.modelData.key) ? "Collapse" : "Expand"
                                    font.pixelSize: 11; padding: 5
                                    onClicked: view.toggleExpanded(catPane.modelData.key)
                                    ToolTip.visible: hovered
                                    ToolTip.delay: 300
                                    ToolTip.text: view.isExpanded(catPane.modelData.key)
                                                  ? "Hide this menu's apps" : "Show this menu's apps"
                                }

                                Item { Layout.fillWidth: true }

                                // sort toggle (only meaningful when apps present)
                                RowLayout {
                                    visible: catPane.modelData.apps.length > 1
                                    spacing: 4
                                    Label { text: "Order:"; font.pixelSize: 11; color: Material.hintTextColor }
                                    Button {
                                        text: catPane.modelData.sort === "alpha-desc" ? "Z–A" : "A–Z"
                                        font.pixelSize: 11; padding: 5
                                        flat: catPane.modelData.sort === "custom"
                                        highlighted: catPane.modelData.sort !== "custom"
                                        onClicked: view.toggleAlphabetical(catPane.index)
                                        ToolTip.visible: hovered
                                        ToolTip.delay: 300
                                        ToolTip.text: "Sort A–Z; click again for Z–A"
                                    }
                                    Button {
                                        text: "Custom"; font.pixelSize: 11; padding: 5
                                        flat: catPane.modelData.sort !== "custom"
                                        highlighted: catPane.modelData.sort === "custom"
                                        onClicked: view.setSort(catPane.index, "custom")
                                    }
                                }
                            }

                            // Apps within this category
                            Repeater {
                                model: catPane.modelData.apps
                                delegate: RowLayout {
                                    id: appRow
                                    required property int index
                                    required property var modelData
                                    visible: view.isExpanded(catPane.modelData.key)
                                    Layout.fillWidth: true
                                    Layout.leftMargin: 34
                                    spacing: 6

                                    Label { text: "•"; color: Material.hintTextColor }
                                    Label {
                                        text: appRow.modelData.name
                                        font.pixelSize: 13
                                        Layout.fillWidth: true
                                        elide: Text.ElideRight
                                    }
                                    // Reordering any app is an explicit Custom-order action.
                                    // Keep the controls visible and named so it is clear how to
                                    // turn a category's order from A-Z into a manual sequence.
                                    Label {
                                        visible: catPane.modelData.apps.length > 1
                                        text: "App:"
                                        font.pixelSize: 11
                                        color: Material.hintTextColor
                                    }
                                    Button {
                                        visible: catPane.modelData.apps.length > 1
                                        text: "↑"; font.pixelSize: 13; padding: 3
                                        implicitWidth: 28; implicitHeight: 26
                                        enabled: appRow.index > 0
                                        onClicked: view.moveApp(catPane.index, appRow.index, -1)
                                        ToolTip.visible: hovered
                                        ToolTip.delay: 300
                                        ToolTip.text: "Move app up and use Custom order"
                                    }
                                    Button {
                                        visible: catPane.modelData.apps.length > 1
                                        text: "↓"; font.pixelSize: 13; padding: 3
                                        implicitWidth: 28; implicitHeight: 26
                                        enabled: appRow.index < catPane.modelData.apps.length - 1
                                        onClicked: view.moveApp(catPane.index, appRow.index, 1)
                                        ToolTip.visible: hovered
                                        ToolTip.delay: 300
                                        ToolTip.text: "Move app down and use Custom order"
                                    }
                                    // move to another folder
                                    Button {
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
                                                    onTriggered: view.moveAppToCat(catPane.index, appRow.index, modelData.key)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            Label {
                                visible: view.isExpanded(catPane.modelData.key) && catPane.modelData.apps.length === 0
                                Layout.leftMargin: 34
                                text: "No apps in this folder."
                                font.pixelSize: 11; color: Material.hintTextColor
                            }
                        }
                    }
                }
            }
        }
    }
}
