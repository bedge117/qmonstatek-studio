import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

ToolBar {
    id: bar
    Material.elevation: 0   // flat/integrated (modern) — the gradient background separates it

    // Modern "pro" banner: a black -> gray vertical gradient with a red accent
    // line along the bottom, instead of a flat bar. Light themes stay flat.
    background: Rectangle {
        id: sbBg
        readonly property bool darkish: uiSettings.theme === "dark" || uiSettings.theme === "hacker"
        gradient: Gradient {
            GradientStop { position: 0.0; color: sbBg.darkish ? "#23272F" : Material.background }
            GradientStop { position: 1.0; color: sbBg.darkish ? "#0F1115" : Material.background }
        }
        Rectangle {
            anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
            height: 2
            color: Material.accent
            opacity: sbBg.darkish ? 0.85 : 0.25
        }
    }

    // Driven by main.qml's periodic qMonstatek update check
    property bool updateAvailable: false
    property string updateVersion: ""
    signal openUpdate()

    // Driven by main.qml's firmware (M1 / ESP32) update check on connect
    property bool fwUpdateAvailable: false
    property string fwUpdateText: ""
    signal openFirmwareUpdate()

    // Guided-setup follow-up: M1 core was installed via DFU Guided Install; the
    // matching ESP firmware still needs flashing.
    property bool setupPending: false
    signal openSetup()

    // Opens the classic companion handoff. This is always available: it is
    // useful for a dual-boot device even before Studio has read firmware info.
    signal openClassicApp()

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: 12
        anchors.rightMargin: 12

        // Connection indicator
        Rectangle {
            width: 10; height: 10
            radius: 5
            color: m1device.connected ? "#3FB86F" : "#F44336"
        }

        Label {
            text: m1device.connected
                  ? m1device.firmwareVersion + " [" + m1device.connectionType + "]"
                  : "No device"
            font.pixelSize: 13
        }

        // Legacy-firmware compatibility indicator — the connected device predates
        // the CRC-table fix; qMonstatek is talking to it in a compat dialect so
        // the user can push the fixing update without DFU.
        Rectangle {
            visible: m1device.connected && m1device.legacyCompatMode
            Layout.leftMargin: 12
            implicitWidth: legacyRow.implicitWidth + 14
            implicitHeight: 22
            radius: 11
            color: "#44FF9800"   // soft fill, no hard border (modern chip)

            RowLayout {
                id: legacyRow
                anchors.centerIn: parent
                spacing: 5
                Label {
                    text: "⚠ Legacy FW — compatibility mode"
                    font.pixelSize: 12
                    color: "#FF9800"
                }
            }
            ToolTip.visible: legacyHover.hovered
            ToolTip.text: "This firmware predates the CRC fix. Updating the firmware "
                        + "from this app will restore normal operation."
            HoverHandler { id: legacyHover }
        }

        // Log-to-file indicator — shows when Debug Terminal logging is enabled,
        // so you can see it's capturing without switching to the debug screen.
        RowLayout {
            visible: m1device.logToFile
            spacing: 5
            Layout.leftMargin: 16

            Rectangle {
                width: 9; height: 9
                radius: 4.5
                color: "#F44336"
                SequentialAnimation on opacity {
                    running: m1device.logToFile
                    loops: Animation.Infinite
                    NumberAnimation { from: 1.0; to: 0.25; duration: 650; easing.type: Easing.InOutQuad }
                    NumberAnimation { from: 0.25; to: 1.0; duration: 650; easing.type: Easing.InOutQuad }
                }
            }
            Label {
                text: "Logging enabled"
                font.pixelSize: 12
                color: "#F44336"
            }
        }

        // qMonstatek update-available indicator (click → About page)
        Rectangle {
            visible: bar.updateAvailable
            Layout.leftMargin: 16
            implicitWidth: updateRow.implicitWidth + 16
            implicitHeight: 22
            radius: 11
            color: "#444CAF50"   // soft fill, no hard border (modern chip)

            RowLayout {
                id: updateRow
                anchors.centerIn: parent
                spacing: 5

                Rectangle {
                    width: 9; height: 9; radius: 4.5
                    color: "#3FB86F"
                    SequentialAnimation on opacity {
                        running: bar.updateAvailable
                        loops: Animation.Infinite
                        NumberAnimation { from: 1.0; to: 0.3; duration: 700; easing.type: Easing.InOutQuad }
                        NumberAnimation { from: 0.3; to: 1.0; duration: 700; easing.type: Easing.InOutQuad }
                    }
                }
                Label {
                    text: "Update available!" + (bar.updateVersion.length > 0 ? "  " + bar.updateVersion : "")
                    font.pixelSize: 12
                    font.bold: true
                    color: "#3FB86F"
                }
            }

            MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: bar.openUpdate()
            }
            ToolTip.visible: updHover.hovered
            ToolTip.text: "A newer qMonstatek is available — click to open the About page and install"
            HoverHandler { id: updHover }
        }

        // Firmware (M1 / ESP32) update-available indicator (click → Firmware Update)
        Rectangle {
            visible: bar.fwUpdateAvailable
            Layout.leftMargin: 16
            implicitWidth: fwUpdateRow.implicitWidth + 16
            implicitHeight: 22
            radius: 11
            color: "#4426A6C6"   // soft teal fill — distinct from the green app chip

            RowLayout {
                id: fwUpdateRow
                anchors.centerIn: parent
                spacing: 5

                Rectangle {
                    width: 9; height: 9; radius: 4.5
                    color: "#26A6C6"
                    SequentialAnimation on opacity {
                        running: bar.fwUpdateAvailable
                        loops: Animation.Infinite
                        NumberAnimation { from: 1.0; to: 0.3; duration: 700; easing.type: Easing.InOutQuad }
                        NumberAnimation { from: 0.3; to: 1.0; duration: 700; easing.type: Easing.InOutQuad }
                    }
                }
                Label {
                    text: bar.fwUpdateText.length > 0 ? bar.fwUpdateText : "Firmware update available!"
                    font.pixelSize: 12
                    font.bold: true
                    color: "#26A6C6"
                }
            }

            MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: bar.openFirmwareUpdate()
            }
            ToolTip.visible: fwUpdHover.hovered
            ToolTip.text: "A newer device firmware is available — click to open Firmware Update"
            HoverHandler { id: fwUpdHover }
        }

        // Guided-setup follow-up chip (amber): finish by installing the ESP firmware
        Rectangle {
            visible: bar.setupPending
            Layout.leftMargin: 16
            implicitWidth: setupRow.implicitWidth + 16
            implicitHeight: 22
            radius: 11
            color: "#44C9A227"

            RowLayout {
                id: setupRow
                anchors.centerIn: parent
                spacing: 5

                Rectangle {
                    width: 9; height: 9; radius: 4.5
                    color: "#C9A227"
                    SequentialAnimation on opacity {
                        running: bar.setupPending
                        loops: Animation.Infinite
                        NumberAnimation { from: 1.0; to: 0.3; duration: 700; easing.type: Easing.InOutQuad }
                        NumberAnimation { from: 0.3; to: 1.0; duration: 700; easing.type: Easing.InOutQuad }
                    }
                }
                Label {
                    text: "Finish setup: install ESP firmware"
                    font.pixelSize: 12
                    font.bold: true
                    color: "#C9A227"
                }
            }

            MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: bar.openSetup()
            }
            ToolTip.visible: setupHover.hovered
            ToolTip.text: "The M1 core is installed — click to flash the matching ESP firmware and finish setup"
            HoverHandler { id: setupHover }
        }

        Item { Layout.fillWidth: true }

        // Battery indicator
        RowLayout {
            visible: m1device.connected
            spacing: 4

            Label {
                // Match the physical M1 status order: battery, percentage, charge.
                text: "🔋"
                font.pixelSize: 14
            }
            Label {
                text: m1device.batteryLevel + "%"
                font.pixelSize: 12
            }
            Label {
                visible: m1device.batteryCharging || m1device.chargeState > 0
                text: "⚡"
                font.pixelSize: 14
            }
        }

        // SD card indicator
        Label {
            visible: m1device.connected && m1device.sdCardPresent
            text: "💾 SD"
            font.pixelSize: 12
            Layout.leftMargin: 12
        }

        // ESP32 indicator
        Label {
            visible: m1device.connected
            text: m1device.esp32Ready ? "📡 ESP OK" : "📡 ESP ✗"
            font.pixelSize: 12
            color: m1device.esp32Ready ? Material.foreground : "#F44336"
            Layout.leftMargin: 12
        }

        Button {
            text: "Open qM"
            flat: true
            font.bold: true
            leftPadding: 10
            rightPadding: 10
            topPadding: 5
            bottomPadding: 5
            contentItem: Label {
                text: parent.text
                font: parent.font
                color: "#3FB86F"
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
            }
            background: Rectangle {
                radius: 4
                color: "transparent"
                border.width: 1
                border.color: "#3FB86F"
            }
            onClicked: bar.openClassicApp()
            ToolTip.visible: classicAppHover.hovered
            ToolTip.text: "Open qMonstatek for a classic C3 firmware device"
            HoverHandler { id: classicAppHover }
        }

        // Connected devices expose the common power actions in one accented
        // control. When disconnected this remains the direct Connect button.
        Button {
            id: deviceControlsButton
            text: m1device.connected ? "Device Controls  ▾" : "Connect"
            highlighted: true
            onClicked: {
                if (m1device.connected) {
                    deviceControlsMenu.open()
                } else {
                    deviceSelector.open()
                }
            }
        }
    }

    Menu {
        id: deviceControlsMenu
        x: Math.max(0, deviceControlsButton.x + deviceControlsButton.width - width)
        y: bar.height
        width: 196

        MenuItem {
            text: "Device Controls"
            enabled: false
            font.bold: true
        }
        MenuSeparator {}
        MenuItem {
            id: disconnectItem
            text: "Disconnect"
            leftPadding: 14
            rightPadding: 14
            contentItem: RowLayout {
                spacing: 10
                Label {
                    text: "🔌"
                    font.pixelSize: 16
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    Layout.preferredWidth: 20
                    Layout.alignment: Qt.AlignVCenter
                }
                Label {
                    text: disconnectItem.text
                    font: disconnectItem.font
                    color: disconnectItem.enabled ? Material.foreground : Material.hintTextColor
                    verticalAlignment: Text.AlignVCenter
                    Layout.fillWidth: true
                    Layout.alignment: Qt.AlignVCenter
                }
            }
            onTriggered: m1device.disconnect()
        }
        MenuItem {
            id: rebootItem
            text: "Reboot"
            leftPadding: 14
            rightPadding: 14
            contentItem: RowLayout {
                spacing: 10
                Label {
                    text: "🔄"
                    font.pixelSize: 16
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    Layout.preferredWidth: 20
                    Layout.alignment: Qt.AlignVCenter
                }
                Label {
                    text: rebootItem.text
                    font: rebootItem.font
                    color: rebootItem.enabled ? Material.foreground : Material.hintTextColor
                    verticalAlignment: Text.AlignVCenter
                    Layout.fillWidth: true
                    Layout.alignment: Qt.AlignVCenter
                }
            }
            onTriggered: rebootConfirm.open()
        }
        MenuItem {
            id: shutdownItem
            text: "Shutdown"
            leftPadding: 14
            rightPadding: 14
            contentItem: RowLayout {
                spacing: 10
                Label {
                    text: "⏻"
                    font.pixelSize: 16
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    Layout.preferredWidth: 20
                    Layout.alignment: Qt.AlignVCenter
                }
                Label {
                    text: shutdownItem.text
                    font: shutdownItem.font
                    color: shutdownItem.enabled ? Material.foreground : Material.hintTextColor
                    verticalAlignment: Text.AlignVCenter
                    Layout.fillWidth: true
                    Layout.alignment: Qt.AlignVCenter
                }
            }
            onTriggered: shutdownConfirm.open()
        }
    }

    Dialog {
        id: rebootConfirm
        parent: Overlay.overlay
        anchors.centerIn: parent
        modal: true
        title: "Reboot M1"
        standardButtons: Dialog.Yes | Dialog.No
        Label {
            width: 330
            wrapMode: Text.WordWrap
            text: "Restart the M1? Your connection will close briefly while it reboots."
        }
        onAccepted: m1device.reboot()
    }

    Dialog {
        id: shutdownConfirm
        parent: Overlay.overlay
        anchors.centerIn: parent
        modal: true
        title: "Shutdown M1"
        standardButtons: Dialog.Yes | Dialog.No
        Label {
            width: 330
            wrapMode: Text.WordWrap
            text: "Power off the M1 completely? You will need to press its physical power button to turn it on again."
        }
        onAccepted: m1device.shutdown()
    }
}
