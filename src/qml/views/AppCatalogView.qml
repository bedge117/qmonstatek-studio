import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts
import QtQuick.Dialogs

// App Catalog — the modular "app store". Lists .m1app apps published to the M1OS
// SDK repo (with category + tags from catalog.json) and installs them straight to
// the M1's SD card (0:/apps/) over the File RPC — no reflashing. Category filter +
// search so a growing catalog stays browsable.
Item {
    id: view

    readonly property string catalogRepo: "bedge117/m1os-sdk"
    readonly property string catalogTag: "apps-v1"

    // ---- LOCAL TEST MODE ----
    // When true, the catalog + .m1app files are read from a folder on THIS PC
    // (localDir) instead of GitHub, so unreleased apps never touch the internet.
    // Populate localDir with: m1os-sdk/publish_local.sh
    // Flip localMode to false to restore the GitHub-published catalog for release.
    readonly property bool   localMode: false
    readonly property string localDir: "D:/M1Projects/m1os-local-catalog"

    // Manifest + downloads use raw.githubusercontent.com / github.com (release
    // download host) — NOT the rate-limited api.github.com.
    readonly property string manifestUrl: localMode
        ? "file:///" + localDir + "/catalog.json"
        : "https://raw.githubusercontent.com/" + catalogRepo + "/main/catalog.json"
    readonly property string dlBase: localMode
        ? ""
        : "https://github.com/" + catalogRepo + "/releases/download/" + catalogTag + "/"

    property var apps: []            // full list: { name, version, file, size, category, tags, desc }
    property var categories: []      // from the manifest
    property var shown: []           // filtered view
    property bool active: false      // supplied by main.qml; hidden StackLayout pages do no device work
    property var installedByFile: ({}) // actual SD apps, keyed by .m1app filename
    property bool installedChecked: false
    property string installedSyncText: "Installed apps will sync when this page opens"
    property var installedSyncedAt: null   // Date of the last successful sync, or null
    property int  syncTick: 0              // bumped by a timer so the "…ago" label re-evaluates
    property string filterCategory: "All"
    property string searchText: ""
    property string installFilter: "all"   // "all" | "installed" | "notinstalled"
    property string status: ""
    property bool loading: false
    property bool installedLoading: false
    property string installing: ""   // .m1app filename currently installing
    property string uninstalling: ""  // .m1app filename currently being removed

    function fmtSize(b) { return b > 1024 ? (b / 1024).toFixed(1) + " KB" : b + " B" }

    // Relative "synced N ago" label. Reads syncTick so the binding re-evaluates
    // each time the timer bumps it — otherwise "just now" would never decay.
    function fmtSyncAgo() {
        var _ = view.syncTick   // establish binding dependency on the tick
        if (!view.installedSyncedAt) return view.installedSyncText
        var s = Math.floor((Date.now() - view.installedSyncedAt.getTime()) / 1000)
        if (s < 10)  return "Installed apps synced just now"
        if (s < 60)  return "Installed apps synced " + s + "s ago"
        var m = Math.floor(s / 60)
        if (m < 60)  return "Installed apps synced " + m + "m ago"
        var h = Math.floor(m / 60)
        if (h < 24)  return "Installed apps synced " + h + "h ago"
        return "Installed apps synced " + Math.floor(h / 24) + "d ago"
    }

    function catalogVersion(app) { return (app.version || "").trim() }
    function installedApp(app) { return view.installedByFile[app.file] || null }

    // Numeric semver comparison. Extra labels (for example "-beta") do not
    // cause a false update prompt; published catalog releases should use x.y.z.
    function compareVersions(a, b) {
        var aa = (a || "").replace(/^v/i, "").split(".")
        var bb = (b || "").replace(/^v/i, "").split(".")
        var maxParts = Math.max(aa.length, bb.length)
        for (var i = 0; i < maxParts; ++i) {
            var av = parseInt(aa[i] || "0")
            var bv = parseInt(bb[i] || "0")
            if (isNaN(av)) av = 0
            if (isNaN(bv)) bv = 0
            if (av !== bv) return av > bv ? 1 : -1
        }
        return 0
    }

    function installLabel(app) {
        if (view.installing === app.file) return "Installing…"
        if (!m1device.connected) return "Connect M1"
        var installed = view.installedApp(app)
        if (!installed) return "Install to SD"
        var available = view.catalogVersion(app)
        var current = (installed.version || "").trim()
        if (available.length > 0 && current.length > 0 && view.compareVersions(available, current) > 0)
            return "Update to v" + available
        return "Reinstall"
    }

    // True if the app is installed AND the catalog has a strictly-newer version.
    function hasUpdate(app) {
        var installed = view.installedApp(app)
        if (!installed) return false
        var available = view.catalogVersion(app)
        var current = (installed.version || "").trim()
        return available.length > 0 && current.length > 0 &&
               view.compareVersions(available, current) > 0
    }

    // Count of installed apps with a pending update (for the "Updates" chip).
    function updateCount() {
        var n = 0
        for (var i = 0; i < view.apps.length; ++i)
            if (view.hasUpdate(view.apps[i])) n++
        return n
    }

    function versionStatus(app) {
        var available = view.catalogVersion(app)
        var installed = view.installedApp(app)
        if (!installed && !view.installedChecked)
            return "Installed version not checked"
        if (!installed)
            return available.length > 0 ? "Available v" + available : "Available"
        var current = (installed.version || "").trim()
        if (current.length === 0)
            return "Installed — version unknown"
        if (available.length === 0)
            return "Installed v" + current
        var comparison = view.compareVersions(available, current)
        if (comparison > 0) return "Update available: v" + current + " → v" + available
        if (comparison < 0) return "Installed v" + current + " (newer than catalog)"
        return "Installed v" + current
    }

    function versionColor(app) {
        var installed = view.installedApp(app)
        var available = view.catalogVersion(app)
        var current = installed ? (installed.version || "").trim() : ""
        if (installed && available.length > 0 && current.length > 0 &&
                view.compareVersions(available, current) > 0)
            return Material.accent
        return Material.hintTextColor
    }

    function refreshInstalledApps() {
        if (!m1device.connected) {
            view.installedByFile = ({})
            view.installedChecked = false
            view.installedLoading = false
            return
        }
        view.installedLoading = true
        m1device.requestAppList()
    }

    function scheduleInstalledCheck() {
        if (!view.active || !m1device.connected || view.installedLoading)
            return
        installedCheckTimer.restart()
    }

    onActiveChanged: {
        if (active)
            scheduleInstalledCheck()
    }

    Timer {
        id: installedCheckTimer
        interval: 450
        repeat: false
        onTriggered: {
            if (view.active && m1device.connected && !view.installedLoading)
                view.refreshInstalledApps()
        }
    }

    // Ticks the relative-time "synced N ago" label so it decays instead of
    // reading a frozen "just now". Only runs while a sync time is on record.
    Timer {
        id: syncAgoTimer
        interval: 10000
        repeat: true
        running: view.installedSyncedAt !== null
        onTriggered: view.syncTick++
    }

    // A completed upload is authoritative for the app Studio just sent. Update
    // that one card locally immediately; the next automatic snapshot check
    // confirms the complete device state without a second install click.
    function markInstalledFromCatalog(fileName) {
        var catalogApp = null
        for (var i = 0; i < view.apps.length; ++i) {
            if (view.apps[i].file === fileName) {
                catalogApp = view.apps[i]
                break
            }
        }
        if (!catalogApp) return

        var updated = ({})
        for (var key in view.installedByFile)
            updated[key] = view.installedByFile[key]
        updated[fileName] = {
            name: catalogApp.name,
            file: catalogApp.file,
            category: catalogApp.category || "",
            version: view.catalogVersion(catalogApp)
        }
        view.installedByFile = updated
    }

    function applyFilter() {
        var q = view.searchText.toLowerCase()
        var out = []

        // "Custom" = apps installed on the device that aren't in the catalog
        // (sideloaded via Browse). Build synthetic cards from the device app list.
        if (view.installFilter === "custom") {
            var inCatalog = ({})
            for (var c = 0; c < view.apps.length; c++)
                inCatalog[view.apps[c].file] = true
            for (var key in view.installedByFile) {
                if (inCatalog[key]) continue
                var dev = view.installedByFile[key]
                var name = (dev && dev.name && dev.name.length > 0) ? dev.name : key
                if (q.length > 0 && name.toLowerCase().indexOf(q) < 0) continue
                out.push({
                    file: key,
                    name: name,
                    version: (dev && dev.version) ? dev.version : "",
                    icon: "🧩",
                    category: "Custom",
                    desc: "Sideloaded — installed from a local file, not in the catalog.",
                    size: (dev && dev.size) ? dev.size : 0,
                    tags: [],
                    custom: true
                })
            }
            view.shown = out
            return
        }

        for (var i = 0; i < view.apps.length; i++) {
            var a = view.apps[i]
            if (view.filterCategory !== "All" && a.category !== view.filterCategory) continue
            if (q.length > 0) {
                var hay = (a.name + " " + (a.desc || "") + " " + ((a.tags || []).join(" "))).toLowerCase()
                if (hay.indexOf(q) < 0) continue
            }
            if (view.installFilter !== "all") {
                var isInstalled = !!view.installedApp(a)
                if (view.installFilter === "installed" && !isInstalled) continue
                if (view.installFilter === "notinstalled" && isInstalled) continue
                if (view.installFilter === "updates" && !view.hasUpdate(a)) continue
            }
            out.push(a)
        }
        view.shown = out
    }
    onFilterCategoryChanged: applyFilter()
    onSearchTextChanged: applyFilter()
    onInstallFilterChanged: applyFilter()
    onInstalledByFileChanged: applyFilter()   // install status feeds the filter

    function parseCatalog(text) {
        try {
            var m = JSON.parse(text)
            view.apps = m.apps || []
            view.categories = m.categories || []
            view.applyFilter()
            view.status = view.apps.length + " app(s) available" + (view.localMode ? " (local)" : "")
        } catch (e) {
            view.status = "Error parsing catalog"
        }
    }

    function refresh() {
        view.loading = true
        view.status = "Loading apps…"

        // LOCAL MODE: read the catalog synchronously via C++ (QML XMLHttpRequest
        // cannot read file:// URLs by default — it just hangs). Reliable, no net.
        if (view.localMode) {
            var text = selfUpdater.readLocalText(view.localDir + "/catalog.json")
            view.loading = false
            if (text && text.length > 0)
                view.parseCatalog(text)
            else
                view.status = "Local catalog not found — run publish_local.sh (" + view.localDir + "/catalog.json)"
            return
        }

        var xhr = new XMLHttpRequest()
        xhr.timeout = 15000
        xhr.ontimeout = function() { view.loading = false; view.status = "Timed out — check your connection." }
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            view.loading = false
            if (xhr.status === 200) {
                view.parseCatalog(xhr.responseText)
            } else if (xhr.status === 0) {
                view.status = "Can't reach the catalog — check your internet/DNS."
            } else {
                view.status = "Error loading catalog (HTTP " + xhr.status + ")"
            }
        }
        xhr.open("GET", view.manifestUrl)
        xhr.setRequestHeader("User-Agent", "qMonstatekStudio")
        xhr.send()
    }

    function install(app) {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        if (view.installing !== "") { view.status = "An install is already in progress."; return }
        view.installing = app.file
        if (view.localMode) {
            // The .m1app is already on disk — upload it straight to the SD card,
            // no network download.
            view.status = "Installing " + app.name + " from local folder…"
            m1device.uploadFile(view.localDir + "/" + app.file, "0:/apps/" + app.file)
        } else {
            view.status = "Downloading " + app.name + "…"
            catalogChecker.downloadAsset(view.dlBase + app.file, selfUpdater.tempDir() + "/" + app.file)
        }
    }

    // Sideload: install a .m1app straight from this PC (no catalog / GitHub), so a
    // developer can test the install workflow before publishing. Uploads to
    // 0:/apps/ exactly like a catalog install; it then shows under "Custom".
    function urlToLocalPath(u) {
        // file:///D:/x -> D:/x  (Windows) ; file:///home/x -> /home/x (POSIX)
        var s = u.toString().replace(/^file:\/{2,3}/, "")
        return decodeURIComponent(s)
    }
    function sideload(fileUrl) {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        if (view.installing !== "" || view.uninstalling !== "") { view.status = "Another operation is in progress."; return }
        var path = view.urlToLocalPath(fileUrl)
        var base = path.split(/[/\\]/).pop()
        if (base.toLowerCase().indexOf(".m1app") < 0) { view.status = "Pick a .m1app file."; return }
        view.installing = base
        view.status = "Installing " + base + " to 0:/apps/…"
        m1device.uploadFile(path, "0:/apps/" + base)
    }

    FileDialog {
        id: sideloadDialog
        title: "Select a .m1app to install"
        nameFilters: ["M1 apps (*.m1app)", "All files (*)"]
        onAccepted: view.sideload(selectedFile)
    }

    // Remove an installed app: confirm, then delete 0:/apps/<file>.m1app off the SD.
    function uninstall(app) {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        if (view.uninstalling !== "" || view.installing !== "") { view.status = "Another operation is in progress."; return }
        confirmUninstall.app = app
        confirmUninstall.open()
    }

    Dialog {
        id: confirmUninstall
        property var app: ({})
        anchors.centerIn: Overlay.overlay
        modal: true
        title: "Remove app"
        standardButtons: Dialog.Yes | Dialog.No
        Label {
            text: "Remove \"" + (confirmUninstall.app.name || "") + "\" from the M1's SD card?\n" +
                  "This deletes 0:/apps/" + (confirmUninstall.app.file || "") + ". It can be reinstalled anytime."
            wrapMode: Text.WordWrap
            width: 320
        }
        onAccepted: {
            view.uninstalling = confirmUninstall.app.file
            view.status = "Removing " + confirmUninstall.app.name + "…"
            m1device.deleteFile("0:/apps/" + confirmUninstall.app.file)
        }
    }

    // download (catalogChecker) -> upload to SD (m1device) -> done
    Connections {
        target: catalogChecker
        function onDownloadComplete(filePath) {
            if (view.installing === "") return
            view.status = "Installing " + view.installing + " to 0:/apps/…"
            m1device.uploadFile(filePath, "0:/apps/" + view.installing)
        }
        function onDownloadError(message) {
            if (view.installing === "") return
            view.status = "Download failed: " + message
            view.installing = ""
        }
    }
    Connections {
        target: m1device
        function onAppListReceived(apps) {
            var byFile = ({})
            for (var i = 0; i < apps.length; ++i) {
                if (apps[i].file && apps[i].file.length > 0)
                    byFile[apps[i].file] = apps[i]
            }
            view.installedByFile = byFile
            view.installedChecked = true
            view.installedLoading = false
            view.installedSyncedAt = new Date()
            view.syncTick++   // force the relative-time label to refresh now
            if (view.apps.length > 0)
                view.status = view.apps.length + " app(s) available · " + apps.length + " installed"
        }
        function onAppListError(message) {
            view.installedLoading = false
            view.installedChecked = false
            view.installedSyncedAt = null
            view.installedSyncText = "Installed-app sync failed"
            if (view.apps.length > 0)
                view.status = "Catalog loaded — installed-app check failed: " + message
        }
        function onFileUploadComplete() {
            if (view.installing === "") return
            view.status = "✓ " + view.installing + " installed to 0:/apps/ — it'll appear in the device Apps menu."
            view.markInstalledFromCatalog(view.installing)
            view.installing = ""
            // Re-query the device so sideloaded apps (not in the catalog) show up
            // under "Custom" with their real name/version.
            view.refreshInstalledApps()
        }
        function onFileDeleteComplete() {
            if (view.uninstalling === "") return
            var removed = view.uninstalling
            // Drop it from the installed map (triggers the filter to re-run).
            var updated = ({})
            for (var key in view.installedByFile)
                if (key !== removed) updated[key] = view.installedByFile[key]
            view.installedByFile = updated
            view.status = "✓ Removed " + removed + " from 0:/apps/."
            view.uninstalling = ""
        }
        function onFileOperationError(message) {
            if (view.uninstalling !== "") {
                view.status = "Remove failed: " + message
                view.uninstalling = ""
                return
            }
            if (view.installing === "") return
            view.status = "Install failed: " + message
            view.installing = ""
        }
    }

    Connections {
        target: m1device
        function onConnectionChanged(connected) {
            if (!connected) {
                installedCheckTimer.stop()
                view.installedByFile = ({})
                view.installedChecked = false
                view.installedLoading = false
                view.installedSyncedAt = null
                view.installedSyncText = "Installed apps will sync when the M1 reconnects"
            } else if (view.active) {
                view.scheduleInstalledCheck()
            }
        }
    }

    Component.onCompleted: refresh()

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 24
        spacing: 14

        Label { text: "App Catalog"; font.pixelSize: 24; font.bold: true }

        Label {
            text: "Install modular apps to your M1's SD card (0:/apps/) — no reflashing. Installed " +
                  "apps show up in the device Apps menu. Published by developers to " + catalogRepo + "."
            wrapMode: Text.WordWrap
            Layout.fillWidth: true
            font.pixelSize: 12
            color: Material.hintTextColor
        }

        // Controls: refresh, status, search
        RowLayout {
            spacing: 12
            Button {
                text: view.loading ? "Loading…" : "Refresh catalog"
                enabled: !view.loading
                // Refresh both the available catalog AND the installed-app
                // snapshot, so "synced N ago" reflects this click (it used to
                // only move when the separate installed-refresh button was used).
                onClicked: {
                    view.refresh()
                    if (m1device.connected && !view.installedLoading)
                        view.refreshInstalledApps()
                }
            }
            Label {
                text: view.installedLoading ? "Checking installed apps…"
                      : (view.installedSyncedAt ? view.fmtSyncAgo() : view.installedSyncText)
                color: Material.hintTextColor
                font.pixelSize: 12
                Layout.alignment: Qt.AlignVCenter
            }
            ToolButton {
                text: "↻"
                enabled: m1device.connected && !view.installedLoading
                onClicked: view.refreshInstalledApps()
                ToolTip.visible: hovered
                ToolTip.text: "Refresh installed apps now"
            }
            TextField {
                Layout.preferredWidth: 240
                placeholderText: "Search apps, tags…"
                text: view.searchText
                onTextEdited: view.searchText = text
            }
            Label {
                text: view.status
                color: Material.hintTextColor
                font.pixelSize: 12
                Layout.alignment: Qt.AlignVCenter
                Layout.fillWidth: true
                elide: Text.ElideRight
            }
        }

        // Category filter chips
        Flow {
            Layout.fillWidth: true
            spacing: 6
            Repeater {
                model: ["All"].concat(view.categories)
                delegate: Button {
                    text: modelData
                    flat: view.filterCategory !== modelData
                    highlighted: view.filterCategory === modelData
                    font.pixelSize: 12
                    padding: 6
                    onClicked: view.filterCategory = modelData
                }
            }
        }

        // Installed-state filter
        RowLayout {
            Layout.fillWidth: true
            spacing: 6
            Label { text: "Show:"; font.pixelSize: 12; color: Material.hintTextColor; Layout.alignment: Qt.AlignVCenter }
            Repeater {
                model: [ { key: "all", label: "All apps" },
                         { key: "installed", label: "Installed" },
                         { key: "notinstalled", label: "Not installed" },
                         { key: "updates", label: "Updates" },
                         { key: "custom", label: "Custom" } ]
                delegate: Button {
                    // The Updates chip shows a live count of apps with a newer
                    // catalog version, e.g. "Updates (2)".
                    text: modelData.key === "updates" && view.updateCount() > 0
                          ? modelData.label + " (" + view.updateCount() + ")"
                          : modelData.label
                    flat: view.installFilter !== modelData.key
                    highlighted: view.installFilter === modelData.key
                    font.pixelSize: 12
                    padding: 6
                    onClicked: view.installFilter = modelData.key
                }
            }

            // Push Browse to the far right of the row.
            Item { Layout.fillWidth: true }

            // Sideload a .m1app straight from this PC — lets a developer test the
            // install workflow before the app is ever published to the catalog.
            Button {
                text: "Browse…"
                enabled: m1device.connected && view.installing === "" && view.uninstalling === ""
                font.pixelSize: 12
                padding: 6
                onClicked: sideloadDialog.open()
                ToolTip.visible: hovered
                ToolTip.text: "Install a .m1app from this PC (sideload)"
            }
        }

        ScrollView {
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true

            ColumnLayout {
                width: parent.width
                spacing: 10

                Repeater {
                    model: view.shown
                    delegate: Pane {
                        Layout.fillWidth: true
                        Material.elevation: 0
                        padding: 14
                        background: Rectangle {
                            radius: 12
                            color: Material.theme === Material.Dark ? Qt.lighter(Material.backgroundColor, 1.35)
                                                                    : Qt.darker(Material.backgroundColor, 1.03)
                            border.width: 1
                            border.color: Material.theme === Material.Dark ? Qt.rgba(1, 1, 1, 0.08)
                                                                           : Qt.rgba(0, 0, 0, 0.10)
                        }
                        RowLayout {
                            anchors.fill: parent
                            spacing: 12
                            // Catalog authors may provide one compact Unicode glyph in
                            // `icon`; keep the puzzle piece as a safe legacy fallback.
                            Label { text: modelData.icon || "🧩"; font.pixelSize: 22; Layout.alignment: Qt.AlignTop; Layout.topMargin: 2 }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 2
                                RowLayout {
                                    spacing: 8
                                    Label { text: modelData.name; font.bold: true; font.pixelSize: 14 }
                                    Rectangle {
                                        visible: view.catalogVersion(modelData).length > 0
                                        radius: 4
                                        color: Qt.rgba(Material.foreground.r, Material.foreground.g, Material.foreground.b, 0.10)
                                        implicitWidth: versionLbl.implicitWidth + 12
                                        implicitHeight: versionLbl.implicitHeight + 4
                                        Label { id: versionLbl; anchors.centerIn: parent; text: "v" + view.catalogVersion(modelData); font.pixelSize: 10; color: Material.hintTextColor }
                                    }
                                    Rectangle {
                                        visible: (modelData.category || "").length > 0
                                        radius: 4
                                        color: Qt.rgba(Material.accent.r, Material.accent.g, Material.accent.b, 0.18)
                                        implicitWidth: catLbl.implicitWidth + 12
                                        implicitHeight: catLbl.implicitHeight + 4
                                        Label { id: catLbl; anchors.centerIn: parent; text: modelData.category; font.pixelSize: 10; color: Material.accent }
                                    }
                                }
                                Label { text: modelData.desc || ""; font.pixelSize: 11; color: Material.hintTextColor; wrapMode: Text.WordWrap; Layout.fillWidth: true }
                                Label { text: view.versionStatus(modelData); font.pixelSize: 10; color: view.versionColor(modelData); Layout.fillWidth: true }
                                Label { text: view.fmtSize(modelData.size) + "   " + ((modelData.tags || []).join(" · ")); font.pixelSize: 10; color: Material.hintTextColor }
                            }
                            // Fixed-width action column so the buttons line up in one
                            // straight edge regardless of how long each app's name is.
                            // All three width constraints are pinned (and the column is
                            // NOT fillWidth) so the column can neither grow past 150 when
                            // the name/desc is short nor shrink below it when it's long —
                            // the buttons render identically on every row.
                            ColumnLayout {
                                Layout.alignment: Qt.AlignVCenter
                                Layout.preferredWidth: 150
                                Layout.minimumWidth: 150
                                Layout.maximumWidth: 150
                                spacing: 6
                                Button {
                                    // Sideloaded (custom) apps have no catalog source to
                                    // (re)install from — only the Uninstall action applies.
                                    visible: !modelData.custom
                                    text: view.installLabel(modelData)
                                    enabled: m1device.connected && view.installing === "" && view.uninstalling === ""
                                    highlighted: true
                                    Layout.fillWidth: true
                                    Layout.preferredWidth: 150
                                    Layout.maximumWidth: 150
                                    onClicked: view.install(modelData)
                                }
                                Button {
                                    text: view.uninstalling === modelData.file ? "Removing…" : "Uninstall"
                                    visible: !!view.installedApp(modelData)
                                    enabled: m1device.connected && view.installing === "" && view.uninstalling === ""
                                    flat: true
                                    Layout.fillWidth: true
                                    Layout.preferredWidth: 150
                                    Layout.maximumWidth: 150
                                    font.pixelSize: 12
                                    Material.foreground: Material.color(Material.Red)
                                    onClicked: view.uninstall(modelData)
                                }
                            }
                        }
                    }
                }

                Label {
                    visible: view.shown.length === 0 && !view.loading
                    text: view.apps.length === 0
                          ? "No apps to show yet. As developers publish apps to the catalog, they'll appear here."
                          : "No apps match this filter."
                    color: Material.hintTextColor
                    font.pixelSize: 12
                    wrapMode: Text.WordWrap
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                }
            }
        }
    }
}
