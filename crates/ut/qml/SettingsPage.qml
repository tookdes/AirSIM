import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Page {
    id: page
    objectName: "settingsPage"
    property var appRoot

    header: PageHeader {
        id: header
        title: T.tr(page.appRoot, "设置")
    }

    Rectangle { anchors.fill: parent; color: "#0d1318" }

    Flickable {
        anchors.fill: parent
        anchors.topMargin: header.height
        contentHeight: col.height + units.gu(4)
        clip: true
        Column {
            id: col
            width: parent.width - units.gu(4)
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: units.gu(1.5)

            Item { width: 1; height: units.gu(1) }

            Label {
                objectName: "settingsStatus"
                width: parent.width
                wrapMode: Text.Wrap
                color: "#edf2f5"
                text: page.appRoot ? page.appRoot.statusText : ""
            }
            Label {
                width: parent.width
                wrapMode: Text.Wrap
                color: "#8ba0ae"
                text: (page.appRoot && page.appRoot.deviceName ? page.appRoot.deviceName : "")
                      + (page.appRoot && page.appRoot.phoneNumber ? " · " + page.appRoot.phoneNumber : "")
            }
            Label {
                objectName: "localModeLabel"
                width: parent.width
                wrapMode: Text.Wrap
                color: "#8ba0ae"
                text: T.tr(page.appRoot, "纯本地 VoWLAN")
            }
            Label {
                objectName: "backgroundHint"
                width: parent.width
                wrapMode: Text.Wrap
                color: "#f0c14b"
                text: T.tr(page.appRoot, "锁屏来电可能收不到。请把应用加入防挂起列表。")
            }
            Label {
                width: parent.width
                wrapMode: Text.Wrap
                color: "#8ba0ae"
                text: T.tr(page.appRoot, "后台接听需在 Tweak Tool 中防止应用挂起。")
            }

            AbstractButton {
                objectName: "pairAction"
                width: parent.width
                height: units.gu(5)
                onClicked: page.appRoot.showPair()
                Rectangle {
                    anchors.fill: parent
                    radius: units.gu(1)
                    color: "#233340"
                    Label {
                        anchors.centerIn: parent
                        text: T.tr(page.appRoot, "配对安卓")
                        color: "#edf2f5"
                    }
                }
            }
            AbstractButton {
                objectName: "refreshAction"
                width: parent.width
                height: units.gu(5)
                onClicked: Api.post("/refresh", {}, function () { page.appRoot.refreshState() })
                Rectangle {
                    anchors.fill: parent
                    radius: units.gu(1)
                    color: "#233340"
                    Label {
                        anchors.centerIn: parent
                        text: T.tr(page.appRoot, "刷新")
                        color: "#edf2f5"
                    }
                }
            }
            AbstractButton {
                objectName: "unpairAction"
                width: parent.width
                height: units.gu(5)
                visible: page.appRoot && page.appRoot.paired
                onClicked: Api.post("/unpair", {}, function () { page.appRoot.refreshState() })
                Rectangle {
                    anchors.fill: parent
                    radius: units.gu(1)
                    color: "#3a1c1c"
                    Label {
                        anchors.centerIn: parent
                        text: T.tr(page.appRoot, "解除配对")
                        color: "#e24b4a"
                    }
                }
            }
        }
    }
}
