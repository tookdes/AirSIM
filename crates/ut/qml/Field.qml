import QtQuick 2.4
import Ubuntu.Components 1.3

// UITK TextField segfaults under offscreen/minimal QPA (OSK handler).
FocusScope {
    id: field

    property string placeholderText: ""
    property bool darkMode: true
    property bool readOnly: false
    property bool echoPassword: false
    property int fontPixelSize: FontUtils.sizeToPixels("medium")
    property string text: ""
    property int inputMethodHints: Qt.ImhNone
    readonly property bool headless: Qt.platform.pluginName === "offscreen"
                                     || Qt.platform.pluginName === "minimal"
    signal accepted()

    height: units.gu(4.8)
    activeFocusOnTab: !field.headless

    Rectangle {
        anchors.fill: parent
        radius: units.gu(0.8)
        color: field.darkMode ? "#151f27" : "#ffffff"
        border.width: inputLoader.item && inputLoader.item.activeFocus ? units.dp(1.5) : units.dp(1)
        border.color: inputLoader.item && inputLoader.item.activeFocus ? "#22b8cf" : (field.darkMode ? "#2b3e4d" : "#c8c8c8")
    }

    Loader {
        id: inputLoader
        anchors.fill: parent
        anchors.leftMargin: units.gu(1.2)
        anchors.rightMargin: units.gu(1.2)
        anchors.topMargin: units.gu(0.6)
        anchors.bottomMargin: units.gu(0.6)
        sourceComponent: field.headless ? labelComp : inputComp
    }

    Component {
        id: inputComp
        TextInput {
            verticalAlignment: TextInput.AlignVCenter
            readOnly: field.readOnly
            echoMode: field.echoPassword ? TextInput.Password : TextInput.Normal
            color: field.darkMode ? "#edf2f5" : "#111111"
            font.pixelSize: field.fontPixelSize
            selectByMouse: true
            clip: true
            text: field.text
            inputMethodHints: field.inputMethodHints
            onTextChanged: field.text = text
            onAccepted: field.accepted()
            Text {
                anchors.fill: parent
                verticalAlignment: TextInput.AlignVCenter
                visible: parent.text.length === 0 && !parent.activeFocus
                color: field.darkMode ? "#6f8796" : "#888888"
                font.pixelSize: parent.font.pixelSize
                text: field.placeholderText
                elide: Text.ElideRight
            }
        }
    }

    Component {
        id: labelComp
        Text {
            verticalAlignment: TextInput.AlignVCenter
            color: field.text.length ? (field.darkMode ? "#edf2f5" : "#111111") : (field.darkMode ? "#6f8796" : "#888888")
            font.pixelSize: field.fontPixelSize
            elide: Text.ElideRight
            text: field.text.length ? field.text : field.placeholderText
        }
    }
}
