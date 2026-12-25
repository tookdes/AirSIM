import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Page {
    id: page
    objectName: "tabsPage"
    property var appRoot
    header: Item { visible: false; height: 0 }

    readonly property bool inCall: !!(page.appRoot && page.appRoot.call)
    readonly property bool ringing: inCall && page.appRoot.call.direction === "incoming"
            && (page.appRoot.call.state === "incoming" || page.appRoot.call.state === "ringing")

    Rectangle { anchors.fill: parent; color: "#0d1318" }

    Column {
        id: body
        anchors.fill: parent
        spacing: 0

        Rectangle {
            objectName: "statusBar"
            width: parent.width
            height: units.gu(6)
            color: "#151f27"
            Label {
                anchors.left: parent.left
                anchors.leftMargin: units.gu(2)
                anchors.verticalCenter: parent.verticalCenter
                color: page.appRoot && page.appRoot.online ? "#3ddc84" : "#f0c14b"
                font.pixelSize: FontUtils.sizeToPixels("small")
                text: page.appRoot ? page.appRoot.statusText : ""
            }
            AbstractButton {
                objectName: "settingsButton"
                anchors.right: parent.right
                anchors.rightMargin: units.gu(1)
                anchors.verticalCenter: parent.verticalCenter
                width: units.gu(5)
                height: units.gu(5)
                onClicked: page.appRoot.showSettings()
                Label {
                    anchors.centerIn: parent
                    text: "⚙"
                    color: "#edf2f5"
                    font.pixelSize: FontUtils.sizeToPixels("large")
                }
            }
        }

        Item {
            width: parent.width
            height: parent.height - units.gu(6) - tabs.height
            DialPad {
                id: dialPad
                objectName: "dialPad"
                anchors.fill: parent
                visible: page.appRoot && page.appRoot.selectedTab === "dial"
                appRoot: page.appRoot
            }
            RecentsPane {
                objectName: "recentsPane"
                anchors.fill: parent
                visible: page.appRoot && page.appRoot.selectedTab === "recents"
                appRoot: page.appRoot
            }
            MessagesPane {
                objectName: "messagesPane"
                anchors.fill: parent
                visible: page.appRoot && page.appRoot.selectedTab === "messages"
                appRoot: page.appRoot
            }
            ContactsPane {
                objectName: "contactsPane"
                anchors.fill: parent
                visible: page.appRoot && page.appRoot.selectedTab === "contacts"
                appRoot: page.appRoot
            }
        }

        Rectangle {
            id: tabs
            objectName: "tabBar"
            width: parent.width
            height: units.gu(7)
            color: "#151f27"
            Row {
                anchors.fill: parent
                Repeater {
                    model: [
                        { id: "dial", title: T.tr(page.appRoot, "拨号") },
                        { id: "recents", title: T.tr(page.appRoot, "最近") },
                        { id: "messages", title: T.tr(page.appRoot, "短信") },
                        { id: "contacts", title: T.tr(page.appRoot, "通讯录") }
                    ]
                    AbstractButton {
                        width: tabs.width / 4
                        height: tabs.height
                        onClicked: page.appRoot.showTab(modelData.id)
                        Column {
                            anchors.centerIn: parent
                            spacing: units.gu(0.3)
                            Label {
                                anchors.horizontalCenter: parent.horizontalCenter
                                text: modelData.title
                                color: page.appRoot && page.appRoot.selectedTab === modelData.id ? "#22b8cf" : "#8ba0ae"
                                font.pixelSize: FontUtils.sizeToPixels("small")
                            }
                        }
                    }
                }
            }
        }
    }

    Rectangle {
        objectName: "callOverlay"
        anchors.fill: parent
        visible: page.inCall
        z: 20
        color: "#0d1318"
        Column {
            anchors.centerIn: parent
            width: parent.width - units.gu(6)
            spacing: units.gu(2)
            Label {
                objectName: "callTitle"
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                color: "#edf2f5"
                font.pixelSize: FontUtils.sizeToPixels("x-large")
                text: page.appRoot && page.appRoot.call
                      ? page.appRoot.displayName(page.appRoot.call.number)
                      : ""
            }
            Label {
                objectName: "callState"
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                color: "#8ba0ae"
                text: page.ringing ? T.tr(page.appRoot, "来电")
                      : (page.appRoot && page.appRoot.pcmReady
                         ? T.tr(page.appRoot, "语音链路已连接")
                         : T.tr(page.appRoot, "正在建立语音链路"))
            }
            Row {
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: units.gu(2)
                visible: page.ringing
                AbstractButton {
                    objectName: "answerButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: Api.post("/answer", {}, function () { page.appRoot.refreshState() })
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#3ddc84"
                        Label {
                            anchors.centerIn: parent
                            text: T.tr(page.appRoot, "接听")
                            color: "#0d1318"
                        }
                    }
                }
                AbstractButton {
                    objectName: "rejectButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: Api.post("/reject", {}, function () { page.appRoot.refreshState() })
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#e24b4a"
                        Label {
                            anchors.centerIn: parent
                            text: T.tr(page.appRoot, "拒接")
                            color: "#ffffff"
                        }
                    }
                }
            }
            Row {
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: units.gu(2)
                visible: !page.ringing
                AbstractButton {
                    objectName: "muteButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: Api.post("/mute", { value: !(page.appRoot && page.appRoot.callMuted) }, function () {
                        page.appRoot.refreshState()
                    })
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#233340"
                        Label {
                            anchors.centerIn: parent
                            text: page.appRoot && page.appRoot.callMuted
                                  ? T.tr(page.appRoot, "取消静音")
                                  : T.tr(page.appRoot, "静音")
                            color: "#edf2f5"
                        }
                    }
                }
                AbstractButton {
                    objectName: "hangupButton"
                    width: units.gu(12)
                    height: units.gu(6)
                    onClicked: Api.post("/hangup", {}, function () { page.appRoot.refreshState() })
                    Rectangle {
                        anchors.fill: parent
                        radius: height / 2
                        color: "#e24b4a"
                        Label {
                            anchors.centerIn: parent
                            text: T.tr(page.appRoot, "挂断")
                            color: "#ffffff"
                        }
                    }
                }
            }
        }
    }
}
