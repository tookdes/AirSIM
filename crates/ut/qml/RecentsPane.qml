import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Item {
    id: pane
    objectName: "recentsInner"
    property var appRoot

    Label {
        objectName: "emptyRecentsLabel"
        anchors.centerIn: parent
        visible: !(pane.appRoot && pane.appRoot.recents && pane.appRoot.recents.length)
        color: "#8ba0ae"
        text: T.tr(pane.appRoot, "暂无通话")
    }

    ListView {
        objectName: "recentsList"
        anchors.fill: parent
        anchors.margins: units.gu(1)
        model: pane.appRoot ? pane.appRoot.recents : []
        clip: true
        visible: pane.appRoot && pane.appRoot.recents && pane.appRoot.recents.length
        delegate: ListItem {
            height: units.gu(7)
            color: "transparent"
            onClicked: {
                Api.post("/dial-number", { number: modelData.number || "" }, function () {
                    pane.appRoot.refreshState(function () {
                        Api.post("/dial", {}, function () { pane.appRoot.refreshState() })
                    })
                })
            }
            Column {
                anchors.verticalCenter: parent.verticalCenter
                anchors.left: parent.left
                anchors.leftMargin: units.gu(2)
                Label {
                    color: modelData.missed ? "#e24b4a" : "#edf2f5"
                    text: pane.appRoot ? pane.appRoot.displayName(modelData.number)
                                       : (modelData.number || "")
                }
                Label {
                    color: "#8ba0ae"
                    font.pixelSize: FontUtils.sizeToPixels("small")
                    text: (modelData.direction === "incoming" ? "↙ " : "↗ ")
                          + (modelData.state || "")
                }
            }
        }
    }
}
