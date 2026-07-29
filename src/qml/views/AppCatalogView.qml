import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

// App Catalog — the modular "app store". Lists prebuilt .m1app apps published to
// the M1OS SDK repo and installs them straight to the M1's SD card (0:/apps/)
// over the File RPC — no reflashing. Developers publish apps to one place; users
// pick what they want and organize the menu.
Item {
    id: view

    readonly property string catalogRepo: "bedge117/m1os-sdk"
    readonly property string catalogTag: "apps-v1"
    property var apps: []            // { name, url, size }
    property string status: ""
    property bool loading: false
    property string installing: ""   // name of the app currently installing

    function fmtSize(b) { return b > 1024 ? (b / 1024).toFixed(1) + " KB" : b + " B" }

    function refresh() {
        view.loading = true
        view.status = "Loading apps from " + catalogRepo + "…"
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            view.loading = false
            if (xhr.status === 200) {
                try {
                    var rel = JSON.parse(xhr.responseText)
                    var a = rel.assets || []
                    var out = []
                    for (var i = 0; i < a.length; i++) {
                        if ((a[i].name || "").indexOf(".m1app") >= 0)
                            out.push({ name: a[i].name, url: a[i].browser_download_url, size: a[i].size || 0 })
                    }
                    view.apps = out
                    view.status = out.length + " app(s) available"
                } catch (e) {
                    view.status = "Error parsing catalog response"
                }
            } else if (xhr.status === 404) {
                view.status = "Catalog not reachable — is " + catalogRepo + " public?"
            } else {
                view.status = "Error loading catalog (HTTP " + xhr.status + ")"
            }
        }
        xhr.open("GET", "https://api.github.com/repos/" + catalogRepo + "/releases/tags/" + catalogTag)
        xhr.send()
    }

    function install(name, url) {
        if (!m1device.connected) { view.status = "Connect your M1 first."; return }
        if (view.installing !== "") { view.status = "An install is already in progress."; return }
        view.installing = name
        view.status = "Downloading " + name + "…"
        catalogChecker.downloadAsset(url, selfUpdater.tempDir() + "/" + name)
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
        spacing: 16

        Label { text: "App Catalog"; font.pixelSize: 24; font.bold: true }

        Label {
            text: "Install modular apps to your M1's SD card (0:/apps/) — no reflashing. Installed " +
                  "apps show up in the device Apps menu, and you arrange them however you like. " +
                  "Published by developers to " + catalogRepo + "."
            wrapMode: Text.WordWrap
            Layout.fillWidth: true
            font.pixelSize: 12
            color: Material.hintTextColor
        }

        RowLayout {
            spacing: 12
            Button {
                text: view.loading ? "Loading…" : "Refresh"
                enabled: !view.loading
                onClicked: view.refresh()
            }
            Label {
                text: view.status
                color: Material.hintTextColor
                font.pixelSize: 12
                Layout.alignment: Qt.AlignVCenter
                Layout.fillWidth: true
                elide: Text.ElideRight
            }
            Label {
                textFormat: Text.RichText
                linkColor: "#8FCBFF"
                font.pixelSize: 12
                text: "<a href='r'>Open on GitHub</a>"
                onLinkActivated: Qt.openUrlExternally("https://github.com/" + view.catalogRepo)
                MouseArea { anchors.fill: parent; acceptedButtons: Qt.NoButton; cursorShape: Qt.PointingHandCursor }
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
                    model: view.apps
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
                            Label { text: "🧩"; font.pixelSize: 22 }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 2
                                Label { text: modelData.name.replace(".m1app", ""); font.bold: true; font.pixelSize: 14 }
                                Label { text: view.fmtSize(modelData.size); font.pixelSize: 11; color: Material.hintTextColor }
                            }
                            Button {
                                text: view.installing === modelData.name ? "Installing…"
                                                                         : (m1device.connected ? "Install to SD" : "Connect M1")
                                enabled: m1device.connected && view.installing === ""
                                highlighted: true
                                onClicked: view.install(modelData.name, modelData.url)
                            }
                        }
                    }
                }

                Label {
                    visible: view.apps.length === 0 && !view.loading
                    text: "No apps to show yet. As developers publish .m1app apps to the catalog, " +
                          "they'll appear here ready to install."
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
