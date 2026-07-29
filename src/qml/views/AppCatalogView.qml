import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

// App Catalog — the modular "app store". Browses apps published to the M1OS SDK
// repo and (soon) installs them straight to the M1's SD card (0:/apps/) over the
// existing File RPC, so users add capability without reflashing. Developers push
// their apps to one place; users pick what they want and organize the menu.
Item {
    id: view

    readonly property string catalogRepo: "bedge117/m1os-sdk"
    property var apps: []
    property string status: ""
    property bool loading: false

    function refresh() {
        view.loading = true
        view.status = "Loading apps from " + catalogRepo + "…"
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            view.loading = false
            if (xhr.status === 200) {
                try {
                    var list = JSON.parse(xhr.responseText)
                    var out = []
                    for (var i = 0; i < list.length; i++) {
                        if (list[i].type === "dir")
                            out.push({ name: list[i].name, path: list[i].path, htmlUrl: list[i].html_url })
                    }
                    view.apps = out
                    view.status = out.length + " app(s) available"
                } catch (e) {
                    view.status = "Error parsing catalog response"
                }
            } else if (xhr.status === 404) {
                view.status = "No apps published yet on " + catalogRepo
            } else {
                view.status = "Error loading catalog (HTTP " + xhr.status + ")"
            }
        }
        xhr.open("GET", "https://api.github.com/repos/" + catalogRepo + "/contents/examples")
        xhr.send()
    }

    Component.onCompleted: refresh()

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 24
        spacing: 16

        Label { text: "App Catalog"; font.pixelSize: 24; font.bold: true }

        Label {
            text: "Browse modular apps and install them to your M1's SD card (0:/apps/) — no " +
                  "reflashing. Installed apps show up in your device menu, and you arrange them " +
                  "however you like. Apps are published by developers to " + catalogRepo + "."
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
            }
            Item { Layout.fillWidth: true }
            Label {
                textFormat: Text.RichText
                linkColor: "#8FCBFF"
                font.pixelSize: 12
                text: "<a href='r'>Open " + view.catalogRepo + " on GitHub</a>"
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
                                Label { text: modelData.name; font.bold: true; font.pixelSize: 14 }
                                Label { text: modelData.path; font.pixelSize: 11; color: Material.hintTextColor }
                            }
                            Button {
                                text: "View"
                                onClicked: Qt.openUrlExternally(modelData.htmlUrl)
                            }
                            Button {
                                text: "Install to SD"
                                enabled: m1device.connected
                                highlighted: true
                                // Install pipeline (download built .m1app -> push to 0:/apps/ over
                                // File RPC) lands with the app build + SD-push wiring.
                                onClicked: view.status = "Install pipeline coming soon — building the " +
                                                         "app + SD-push flow. For now, use View to see the source."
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
