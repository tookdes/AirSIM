import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Item {
    id: pane
    objectName: "messagesInner"
    property var appRoot

    AbstractButton {
        objectName: "composeButton"
        anchors.top: parent.top
        anchors.right: parent.right
        anchors.margins: units.gu(1)
        width: units.gu(12)
        height: units.gu(4)
        z: 2
        onClicked: pane.appRoot.showCompose("")
        Rectangle {
            anchors.fill: parent
            radius: units.gu(1)
            color: "#233340"
            Label {
                anchors.centerIn: parent
                text: T.tr(pane.appRoot, "撰写短信")
                color: "#edf2f5"
                font.pixelSize: FontUtils.sizeToPixels("small")
            }
        }
    }

    Label {
        objectName: "emptyMessagesLabel"
        anchors.centerIn: parent
        visible: !(pane.appRoot && pane.appRoot.conversations && pane.appRoot.conversations.length)
        color: "#8ba0ae"
        text: T.tr(pane.appRoot, "暂无短信")
    }

    ListView {
        objectName: "conversationList"
        anchors.fill: parent
        anchors.topMargin: units.gu(6)
        model: pane.appRoot ? pane.appRoot.conversations : []
        clip: true
        visible: pane.appRoot && pane.appRoot.conversations && pane.appRoot.conversations.length
        delegate: ListItem {
            height: units.gu(8)
            color: "transparent"
            onClicked: pane.appRoot.showConversation(modelData.sender)
            Column {
                anchors.verticalCenter: parent.verticalCenter
                anchors.left: parent.left
                anchors.leftMargin: units.gu(2)
                anchors.right: parent.right
                anchors.rightMargin: units.gu(2)
                Row {
                    width: parent.width
                    spacing: units.gu(1)
                    Label {
                        width: simTag.visible ? (parent.width - simTag.implicitWidth - units.gu(1)) : parent.width
                        elide: Text.ElideRight
                        color: "#edf2f5"
                        textFormat: Text.PlainText
                        text: pane.appRoot ? pane.appRoot.displayName(modelData.sender)
                                           : (modelData.sender || "")
                    }
                    Label {
                        id: simTag
                        visible: !!(modelData.simLabel)
                        color: "#22b8cf"
                        font.pixelSize: FontUtils.sizeToPixels("x-small")
                        textFormat: Text.PlainText
                        text: modelData.simLabel || ""
                    }
                }
                Label {
                    width: parent.width
                    color: "#8ba0ae"
                    elide: Text.ElideRight
                    textFormat: Text.PlainText
                    text: modelData.preview || ""
                }
            }
        }
    }
}
