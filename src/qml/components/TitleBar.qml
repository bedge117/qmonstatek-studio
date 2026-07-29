import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

// Custom window title bar for the frameless window: logo + title + min/max/close,
// draggable to move the window. Modern, GPU-app chrome that sets Studio apart
// from the native-framed qM Desktop / qM Studio classic apps.
Rectangle {
    id: tb
    implicitHeight: 38

    property string winTitle: "qMonstatek Studio"
    property bool maximized: false
    signal minimize()
    signal toggleMax()
    signal closeWindow()
    signal startMove()

    readonly property bool darkish: uiSettings.theme === "dark" || uiSettings.theme === "hacker"
    color: darkish ? "#0C0E11" : Material.background

    // Drag anywhere on the empty bar to move the window (buttons grab their own
    // taps first, so this only fires on the empty area).
    DragHandler {
        target: null
        onActiveChanged: if (active) tb.startMove()
    }
    TapHandler {
        onDoubleTapped: tb.toggleMax()
    }

    // thin red accent hairline along the bottom
    Rectangle {
        anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
        height: 1
        color: Material.accent
        opacity: tb.darkish ? 0.55 : 0.15
    }

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: 10
        spacing: 8

        Image {
            source: "qrc:/icons/logo.png"
            Layout.preferredWidth: 22
            Layout.preferredHeight: 22
            Layout.alignment: Qt.AlignVCenter
            fillMode: Image.PreserveAspectFit
            smooth: true
            mipmap: true
        }
        Label {
            text: tb.winTitle
            font.pixelSize: 13
            font.bold: true
            font.letterSpacing: 0.5
            color: Material.foreground
            Layout.alignment: Qt.AlignVCenter
        }

        Item { Layout.fillWidth: true }

        // Window control buttons
        Repeater {
            model: [
                { glyph: "–", act: "min"   },
                { glyph: tb.maximized ? "❐" : "☐", act: "max" },
                { glyph: "✕", act: "close" }
            ]
            delegate: Rectangle {
                Layout.fillHeight: true
                Layout.preferredWidth: 46
                color: btnHover.hovered
                       ? (modelData.act === "close" ? Material.accent : Qt.rgba(1, 1, 1, 0.10))
                       : "transparent"
                Label {
                    anchors.centerIn: parent
                    text: modelData.glyph
                    font.pixelSize: modelData.act === "close" ? 13 : 15
                    color: (modelData.act === "close" && btnHover.hovered) ? "#FFFFFF"
                                                                           : Material.foreground
                }
                HoverHandler { id: btnHover }
                TapHandler {
                    onTapped: {
                        if (modelData.act === "min")       tb.minimize()
                        else if (modelData.act === "max")  tb.toggleMax()
                        else                               tb.closeWindow()
                    }
                }
            }
        }
    }
}
