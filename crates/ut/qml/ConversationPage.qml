import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Page {
    id: page
    objectName: "conversationPage"
    property var appRoot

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
        Api.post("/compose", {
            number: page.appRoot.conversationSender,
            body: bodyField.text
        }, function () {
            Api.post("/sms/send", {}, function () {
                page.appRoot.refreshState()
            })
        })
    }

    ListView {
        objectName: "threadList"
        anchors.top: parent.top
        anchors.topMargin: header.height
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: composer.top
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
                height: bodyLabel.implicitHeight + units.gu(2)
                radius: units.gu(1)
                color: modelData.outgoing ? "#1b5e3a" : "#151f27"
                Label {
                    id: bodyLabel
                    anchors.margins: units.gu(1)
                    anchors.fill: parent
                    wrapMode: Text.Wrap
                    color: "#edf2f5"
                    text: modelData.content
                }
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
