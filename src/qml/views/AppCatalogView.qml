import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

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
    readonly property bool   localMode: true
    readonly property string localDir: "D:/M1Projects/m1os-local-catalog"

    // Manifest + downloads use raw.githubusercontent.com / github.com (release
    // download host) — NOT the rate-limited api.github.com.
    readonly property string manifestUrl: localMode
        ? "file:///" + localDir + "/catalog.json"
        : "https://raw.githubusercontent.com/" + catalogRepo + "/main/catalog.json"
    readonly property string dlBase: localMode
        ? ""
        : "https://github.com/" + catalogRepo + "/releases/download/" + catalogTag + "/"

    property var apps: []            // full list: { name, file, size, category, tags, desc }
    property var categories: []      // from the manifest
    property var shown: []           // filtered view
    property string filterCategory: "All"
    property string searchText: ""
    property string status: ""
    property bool loading: false
    property string installing: ""   // .m1app filename currently installing

    function fmtSize(b) { return b > 1024 ? (b / 1024).toFixed(1) + " KB" : b + " B" }

    function applyFilter() {
        var q = view.searchText.toLowerCase()
        var out = []
        for (var i = 0; i < view.apps.length; i++) {
            var a = view.apps[i]
            if (view.filterCategory !== "All" && a.category !== view.filterCategory) continue
            if (q.length > 0) {
                var hay = (a.name + " " + (a.desc || "") + " " + ((a.tags || []).join(" "))).toLowerCase()
                if (hay.indexOf(q) < 0) continue
            }
            out.push(a)
        }
        view.shown = out
    }
    onFilterCategoryChanged: applyFilter()
    onSearchTextChanged: applyFilter()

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
        function onFileUploadComplete() {
            if (view.installing === "") return
            view.status = "✓ " + view.installing + " installed to 0:/apps/ — it'll appear in the device Apps menu."
            view.installing = ""
        }
        function onFileOperationError(message) {
            if (view.installing === "") return
            view.status = "Install failed: " + message
            view.installing = ""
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
                text: view.loading ? "Loading…" : "Refresh"
                enabled: !view.loading
                onClicked: view.refresh()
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
                            Label { text: "🧩"; font.pixelSize: 22; Layout.alignment: Qt.AlignTop; Layout.topMargin: 2 }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 2
                                RowLayout {
                                    spacing: 8
                                    Label { text: modelData.name; font.bold: true; font.pixelSize: 14 }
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
                                Label { text: view.fmtSize(modelData.size) + "   " + ((modelData.tags || []).join(" · ")); font.pixelSize: 10; color: Material.hintTextColor }
                            }
                            Button {
                                text: view.installing === modelData.file ? "Installing…"
                                                                         : (m1device.connected ? "Install to SD" : "Connect M1")
                                enabled: m1device.connected && view.installing === ""
                                highlighted: true
                                Layout.alignment: Qt.AlignVCenter
                                onClicked: view.install(modelData)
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
