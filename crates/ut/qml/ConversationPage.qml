import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Page {
    id: page
    objectName: "conversationPage"
    property var appRoot
    property string selectedSimId: ""
    property bool simEdited: false

    function syncSuggestedSim() {
        if (!page.appRoot) return
        if (page.selectedSimId && !page.appRoot.findSimSlot(page.selectedSimId)) {
            page.selectedSimId = ""
            page.simEdited = false
        }
        if (!page.simEdited) {
            page.selectedSimId = page.appRoot.suggestedSimForSender(page.appRoot.conversationSender)
        }
    }

    Component.onCompleted: syncSuggestedSim()
    Connections {
        target: page.appRoot
        onConversationsChanged: page.syncSuggestedSim()
        onSimSlotsChanged: page.syncSuggestedSim()
        onConversationSenderChanged: {
            page.simEdited = false
            page.syncSuggestedSim()
        }
    }

    header: PageHeader {
        id: header
        title: (page.appRoot && page.appRoot.conversationSender)
               ? page.appRoot.displayName(page.appRoot.conversationSender)
               : T.tr(page.appRoot, "短信")
    }

    readonly property var thread: {
        var all = page.appRoot ? page.appRoot.sms : []
        var sender = page.appRoot ? page.appRoot.conversationSender : ""
        var out = []
        for (var i = all.length - 1; i >= 0; i--) {
            if (all[i].sender === sender) out.push(all[i])
        }
        return out
    }

    Rectangle { anchors.fill: parent; color: "#0d1318" }

    function sendReply() {
        var sent = bodyField.text
        page.appRoot.send(page.appRoot.conversationSender, sent, function () {
            if (bodyField && bodyField.text === sent) bodyField.text = ""
        }, page.selectedSimId)
    }

    ListView {
        objectName: "threadList"
        anchors.top: parent.top
        anchors.topMargin: header.height
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: simBar.top
        model: page.thread
        clip: true
        delegate: Item {
            width: ListView.view.width
            height: bubble.height + units.gu(1)
            Rectangle {
                id: bubble
                objectName: "smsBubble"
                anchors.margins: units.gu(1)
                anchors.left: modelData.outgoing ? undefined : parent.left
                anchors.right: modelData.outgoing ? parent.right : undefined
                width: Math.min(parent.width * 0.75, units.gu(32))
                height: bubbleCol.implicitHeight + units.gu(2)
                radius: units.gu(1)
                color: modelData.outgoing ? "#1b5e3a" : "#151f27"
                Column {
                    id: bubbleCol
                    anchors.margins: units.gu(1)
                    anchors.fill: parent
                    spacing: units.gu(0.4)
                    Label {
                        id: bodyLabel
                        width: parent.width
                        wrapMode: Text.Wrap
                        color: "#edf2f5"
                        textFormat: Text.PlainText
                        text: modelData.content
                    }
                    Label {
                        visible: !!(modelData.simLabel)
                        width: parent.width
                        font.pixelSize: FontUtils.sizeToPixels("xx-small")
                        color: modelData.outgoing ? "#bfe8cf" : "#8ba0ae"
                        horizontalAlignment: modelData.outgoing ? Text.AlignRight : Text.AlignLeft
                        textFormat: Text.PlainText
                        text: modelData.simLabel || ""
                    }
                }
            }
        }
    }

    AbstractButton {
        id: simBar
        objectName: "replySimButton"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: composer.top
        anchors.leftMargin: units.gu(1)
        anchors.rightMargin: units.gu(1)
        anchors.bottomMargin: visible ? units.gu(0.5) : 0
        height: visible ? units.gu(3.6) : 0
        visible: !!(page.appRoot && page.appRoot.simSlots && page.appRoot.simSlots.length > 1)
        onClicked: {
            page.simEdited = true
            page.selectedSimId = page.appRoot.nextSimId(page.selectedSimId)
        }
        Rectangle {
            anchors.fill: parent
            radius: units.gu(0.8)
            color: "#151f27"
            Label {
                anchors.centerIn: parent
                width: parent.width - units.gu(2)
                horizontalAlignment: Text.AlignHCenter
                elide: Text.ElideRight
                color: "#22b8cf"
                font.pixelSize: FontUtils.sizeToPixels("small")
                text: T.tr(page.appRoot, "发送线路") + ": "
                      + (page.appRoot ? page.appRoot.simDisplayName(page.selectedSimId) : "")
            }
        }
    }

    Row {
        id: composer
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.margins: units.gu(1)
        spacing: units.gu(1)
        Field {
            id: bodyField
            objectName: "replyField"
            width: parent.width - units.gu(10)
            placeholderText: T.tr(page.appRoot, "短信内容")
            text: page.appRoot ? page.appRoot.composeBody : ""
            onAccepted: page.sendReply()
        }
        AbstractButton {
            id: sendBtn
            objectName: "replySendButton"
            width: units.gu(8)
            height: units.gu(4.8)
            onClicked: page.sendReply()
            Rectangle {
                anchors.fill: parent
                radius: units.gu(1)
                color: "#22b8cf"
                Label {
                    anchors.centerIn: parent
                    text: T.tr(page.appRoot, "发送")
                    color: "#0d1318"
                }
            }
        }
    }
}
