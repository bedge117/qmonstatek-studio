import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

Item {
    id: view

    ListModel {
        id: repoModel
        ListElement {
            url: "bedge117/M1"
            label: "bedge117/M1 (C3 Enhanced)"
            isDefault: true
            status: ""
            checking: false
            releaseUrl: ""
            assetUrl: ""
            assetName: ""
        }
        ListElement {
            url: "sincere360/M1_SiN360"
            label: "sincere360/M1_SiN360"
            isDefault: false
            status: ""
            checking: false
            releaseUrl: ""
            assetUrl: ""
            assetName: ""
        }
        ListElement {
            url: "VintageVolts/M1_VintageVolts"
            label: "VintageVolts/M1_VintageVolts"
            isDefault: false
            status: ""
            checking: false
            releaseUrl: ""
            assetUrl: ""
            assetName: ""
        }
        ListElement {
            url: "hapaxx11/M1"
            label: "hapaxx11/M1 (Hapax)"
            isDefault: false
            status: ""
            checking: false
            releaseUrl: ""
            assetUrl: ""
            assetName: ""
        }
        ListElement {
            url: "dagnazty/M1_T-1000"
            label: "dagnazty/M1_T-1000"
            isDefault: false
            status: ""
            checking: false
            releaseUrl: ""
            assetUrl: ""
            assetName: ""
        }
        ListElement {
            url: "RogueMaster/M1"
            label: "RogueMaster/M1"
            isDefault: false
            status: ""
            checking: false
            releaseUrl: ""
            assetUrl: ""
            assetName: ""
        }
        ListElement {
            url: "Monstatek/M1"
            label: "Monstatek/M1 (Official)"
            isDefault: false
            status: ""
            checking: false
            releaseUrl: ""
            assetUrl: ""
            assetName: ""
        }
    }

    ButtonGroup { id: repoGroup }

    // Pick the M1 firmware .bin from a release's assets: prefer the CRC-injected
    // *_wCRC.bin, then any .bin that isn't an ESP/factory image.
    function pickM1Asset(assets) {
        if (!assets) return null
        var i, n
        for (i = 0; i < assets.length; i++) {
            n = (assets[i].name || "").toLowerCase()
            if (n.indexOf("wcrc") >= 0 && n.indexOf(".bin") >= 0 &&
                n.indexOf("esp") < 0 && n.indexOf("factory") < 0)
                return assets[i]
        }
        for (i = 0; i < assets.length; i++) {
            n = (assets[i].name || "").toLowerCase()
            if (n.indexOf(".bin") >= 0 && n.indexOf("esp") < 0 && n.indexOf("factory") < 0)
                return assets[i]
        }
        return null
    }

    function checkLatest(index) {
        repoModel.setProperty(index, "checking", true)
        repoModel.setProperty(index, "status", "Checking...")
        repoModel.setProperty(index, "releaseUrl", "")
        repoModel.setProperty(index, "assetUrl", "")
        repoModel.setProperty(index, "assetName", "")

        var repo = repoModel.get(index).url
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE) {
                repoModel.setProperty(index, "checking", false)
                if (xhr.status === 200) {
                    try {
                        var json = JSON.parse(xhr.responseText)
                        var dateStr = json.published_at ? json.published_at.substring(0, 10) : ""
                        var result = "Latest: " + json.tag_name
                        if (dateStr.length > 0)
                            result += "  (" + dateStr + ")"
                        repoModel.setProperty(index, "status", result)
                        repoModel.setProperty(index, "releaseUrl",
                            json.html_url || ("https://github.com/" + repo + "/releases/tag/" + json.tag_name))
                        var asset = view.pickM1Asset(json.assets)
                        if (asset) {
                            repoModel.setProperty(index, "assetUrl", asset.browser_download_url || "")
                            repoModel.setProperty(index, "assetName", asset.name || "")
                        }
                    } catch (e) {
                        repoModel.setProperty(index, "status", "Error parsing response")
                    }
                } else if (xhr.status === 404) {
                    repoModel.setProperty(index, "status", "No release candidates found")
                } else {
                    repoModel.setProperty(index, "status", "Error checking repository (HTTP " + xhr.status + ")")
                }
            }
        }
        xhr.open("GET", "https://api.github.com/repos/" + repo + "/releases/latest")
        xhr.setRequestHeader("User-Agent", "qMonstatek/1.0")
        xhr.setRequestHeader("Accept", "application/vnd.github.v3+json")
        xhr.send()
    }

    // ── ESP32 firmware repo (independent, persisted via esp32Checker) ──
    property string espStatus: ""
    property bool   espChecking: false
    property string espReleaseUrl: ""
    property string espAssetUrl: ""
    property string espAssetName: ""

    function pickEspAsset(assets) {
        if (!assets) return null
        var i, n
        for (i = 0; i < assets.length; i++) {
            n = (assets[i].name || "").toLowerCase()
            if (n.indexOf("factory") >= 0 && n.indexOf(".bin") >= 0 && n.indexOf(".md5") < 0)
                return assets[i]
        }
        for (i = 0; i < assets.length; i++) {
            n = (assets[i].name || "").toLowerCase()
            if (n.indexOf(".bin") >= 0 && n.indexOf(".md5") < 0)
                return assets[i]
        }
        return null
    }

    function checkLatestEsp() {
        if (esp32Checker.repoUrl.length === 0) { view.espStatus = "No ESP repo selected."; return }
        view.espChecking = true; view.espStatus = "Checking..."
        view.espReleaseUrl = ""; view.espAssetUrl = ""; view.espAssetName = ""
        var repo = esp32Checker.repoUrl
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE) {
                view.espChecking = false
                if (xhr.status === 200) {
                    try {
                        var json = JSON.parse(xhr.responseText)
                        var d = json.published_at ? json.published_at.substring(0, 10) : ""
                        view.espStatus = "Latest: " + json.tag_name + (d.length > 0 ? "  (" + d + ")" : "")
                        view.espReleaseUrl = json.html_url || ("https://github.com/" + repo + "/releases/tag/" + json.tag_name)
                        var a = view.pickEspAsset(json.assets)
                        if (a) { view.espAssetUrl = a.browser_download_url || ""; view.espAssetName = a.name || "" }
                    } catch (e) { view.espStatus = "Error parsing response" }
                } else if (xhr.status === 404) {
                    view.espStatus = "No release candidates found"
                } else {
                    view.espStatus = "Error checking repository (HTTP " + xhr.status + ")"
                }
            }
        }
        xhr.open("GET", "https://api.github.com/repos/" + repo + "/releases/latest")
        xhr.setRequestHeader("User-Agent", "qMonstatek/1.0")
        xhr.setRequestHeader("Accept", "application/vnd.github.v3+json")
        xhr.send()
    }

    ScrollView {
        anchors.fill: parent
        contentWidth: availableWidth

        ColumnLayout {
            width: view.width
            spacing: 16

            Label {
                text: "Settings"
                font.pixelSize: 24
                font.bold: true
                Layout.topMargin: 24
                Layout.leftMargin: 24
            }

            // Firmware update sources (hardcoded to the M1OS product family)
            GroupBox {
                title: "Update Sources"
                Layout.fillWidth: true
                Layout.leftMargin: 24
                Layout.rightMargin: 24

                ColumnLayout {
                    anchors.fill: parent
                    spacing: 4

                    Label {
                        text: "Update sources are fixed to the M1OS product family — not user-selectable."
                        font.pixelSize: 11
                        color: Material.hintTextColor
                        wrapMode: Text.WordWrap
                        Layout.fillWidth: true
                        Layout.bottomMargin: 4
                    }
                    Label { text: "M1 firmware:  bedge117/M1OS"; font.pixelSize: 13 }
                    Label { text: "ESP32 brain:  bedge117/m1-esp32-brain"; font.pixelSize: 13 }
                    Label { text: "App SDK:  bedge117/m1os-sdk"; font.pixelSize: 13 }
                    Label { text: "This app:  bedge117/qmonstatek-studio"; font.pixelSize: 13 }
                }
            }

            // Screen Mirror Settings
            GroupBox {
                title: "Screen Mirror"
                Layout.fillWidth: true
                Layout.leftMargin: 24
                Layout.rightMargin: 24

                ColumnLayout {
                    anchors.fill: parent
                    spacing: 8

                    RowLayout {
                        Label { text: "Default FPS:" }
                        SpinBox {
                            id: defaultFps
                            from: 1; to: 15; value: 10
                        }
                    }

                    Label {
                        text: "Higher FPS uses more bandwidth. 10 FPS recommended."
                        font.pixelSize: 11
                        color: Material.hintTextColor
                    }
                }
            }

            // Connection Settings
            GroupBox {
                title: "Connection"
                Layout.fillWidth: true
                Layout.leftMargin: 24
                Layout.rightMargin: 24

                ColumnLayout {
                    anchors.fill: parent
                    spacing: 8

                    CheckBox {
                        id: autoConnectCheck
                        text: "Auto-connect when M1 device is detected"
                        checked: true
                    }

                    Label {
                        text: "When enabled, qMonstatek will automatically connect to " +
                              "the first M1 device detected on USB."
                        font.pixelSize: 11
                        color: Material.hintTextColor
                        wrapMode: Text.WordWrap
                        Layout.fillWidth: true
                    }
                }
            }

            // Theme
            GroupBox {
                title: "Appearance"
                Layout.fillWidth: true
                Layout.leftMargin: 24
                Layout.rightMargin: 24

                ColumnLayout {
                    anchors.fill: parent
                    spacing: 10

                    RowLayout {
                        Label { text: "Theme:" }

                        ButtonGroup { id: themeGroup }

                        RadioButton {
                            id: darkRadio
                            text: "Dark"
                            ButtonGroup.group: themeGroup
                            onClicked: uiSettings.theme = "dark"
                        }
                        RadioButton {
                            id: lightRadio
                            text: "Light"
                            ButtonGroup.group: themeGroup
                            onClicked: uiSettings.theme = "light"
                        }
                        RadioButton {
                            id: chromeRadio
                            text: "Chrome"
                            ButtonGroup.group: themeGroup
                            onClicked: uiSettings.theme = "chrome"
                        }
                        RadioButton {
                            id: hackerRadio
                            text: "Hacker"
                            ButtonGroup.group: themeGroup
                            onClicked: uiSettings.theme = "hacker"
                        }

                        // Reflect the persisted setting on load
                        Component.onCompleted: {
                            if (uiSettings.theme === "light")       lightRadio.checked = true
                            else if (uiSettings.theme === "chrome") chromeRadio.checked = true
                            else if (uiSettings.theme === "hacker") hackerRadio.checked = true
                            else                                    darkRadio.checked = true
                        }
                    }

                    // App accent color (persisted; drives Material.accent app-wide)
                    RowLayout {
                        spacing: 10
                        Label { text: "Accent color:" }
                        Repeater {
                            model: [
                                { key: "red",     col: "#E01E2D", label: "Crimson (default)" },
                                { key: "green",   col: "#3FB86F", label: "Emerald" },
                                { key: "magenta", col: "#E24C82", label: "Monstatek magenta" },
                                { key: "indigo",  col: "#7C6CF0", label: "Indigo" },
                                { key: "amber",   col: "#F0A83A", label: "Amber" },
                                { key: "cyan",    col: "#2CB8C6", label: "Cyan" }
                            ]
                            delegate: Rectangle {
                                width: 26; height: 26; radius: 13
                                color: modelData.col
                                border.color: uiSettings.accent === modelData.key ? Material.foreground : "#88808080"
                                border.width: uiSettings.accent === modelData.key ? 3 : 1
                                ToolTip.visible: acHover.hovered
                                ToolTip.delay: 300
                                ToolTip.text: modelData.label
                                HoverHandler { id: acHover }
                                MouseArea {
                                    anchors.fill: parent
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: uiSettings.accent = modelData.key
                                }
                            }
                        }
                    }

                    // M1 device-skin case colour (shown on Screen Mirror & Device Info)
                    RowLayout {
                        spacing: 10
                        Label { text: "M1 case color:" }
                        Repeater {
                            model: [
                                { key: "white",  col: "#FCFCFD",  label: "White" },
                                { key: "black",  col: "#202124",  label: "Black" },
                                { key: "clear",  col: "#80CBD2DC", label: "Clear" },
                                { key: "orange", col: "#F57C00",  label: "Orange" },
                                { key: "green",  col: "#43A047",  label: "Green" },
                                { key: "red",    col: "#D32F2F",  label: "Red" }
                            ]
                            delegate: Rectangle {
                                width: 26; height: 26; radius: 13
                                color: modelData.col
                                border.color: uiSettings.caseColor === modelData.key ? Material.accent : "#88808080"
                                border.width: uiSettings.caseColor === modelData.key ? 3 : 1
                                ToolTip.visible: swHover.hovered
                                ToolTip.delay: 300
                                ToolTip.text: modelData.label
                                HoverHandler { id: swHover }
                                MouseArea {
                                    anchors.fill: parent
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: uiSettings.caseColor = modelData.key
                                }
                            }
                        }
                    }
                }
            }

            Item { height: 24 }
        }
    }
}
