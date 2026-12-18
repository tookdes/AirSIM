import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Item {
    id: pad
    objectName: "dialPadInner"
    property var appRoot

    Column {
        anchors.fill: parent
        anchors.margins: units.gu(2)
        spacing: units.gu(1.5)

        Label {
            objectName: "dialNumberLabel"
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            color: "#edf2f5"
            font.pixelSize: FontUtils.sizeToPixels("x-large")
            text: pad.appRoot && pad.appRoot.dialNumber.length
                  ? pad.appRoot.dialNumber
                  : T.tr(pad.appRoot, "请输入号码")
            elide: Text.ElideLeft
        }

        Grid {
            id: keys
            width: parent.width
            columns: 3
            columnSpacing: units.gu(1)
            rowSpacing: units.gu(1)
            Repeater {
                model: ["1","2","3","4","5","6","7","8","9","*","0","#"]
                AbstractButton {
                    objectName: "dialKey" + modelData
                    width: (keys.width - units.gu(2)) / 3
                    height: units.gu(7)
                    onClicked: {
                        var next = (pad.appRoot.dialNumber || "") + modelData
                        Api.post("/dial-number", { number: next }, function () {
                            pad.appRoot.refreshState()
                        })
                    }
                    Rectangle {
                        anchors.fill: parent
                        radius: units.gu(1)
                        color: "#151f27"
                        Label {
                            anchors.centerIn: parent
                            text: modelData
                            color: "#edf2f5"
                            font.pixelSize: FontUtils.sizeToPixels("large")
                        }
                    }
                }
            }
        }

        Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: units.gu(2)
            AbstractButton {
                objectName: "dialButton"
                width: units.gu(16)
                height: units.gu(6)
                onClicked: Api.post("/dial", {}, function (status, data) {
                    if (status !== 200 && data && data.error)
                        pad.appRoot.errorMessage = data.error.message || ""
                    pad.appRoot.refreshState()
                })
                Rectangle {
                    anchors.fill: parent
                    radius: height / 2
                    color: "#3ddc84"
                    Label {
                        anchors.centerIn: parent
                        text: T.tr(pad.appRoot, "拨号")
                        color: "#0d1318"
                        font.bold: true
                    }
                }
            }
            AbstractButton {
                objectName: "backspaceButton"
                width: units.gu(8)
                height: units.gu(6)
                onClicked: {
                    var cur = pad.appRoot.dialNumber || ""
                    Api.post("/dial-number", { number: cur.substring(0, Math.max(0, cur.length - 1)) }, function () {
                        pad.appRoot.refreshState()
                    })
                }
                Rectangle {
                    anchors.fill: parent
                    radius: height / 2
                    color: "#233340"
                    Label {
                        anchors.centerIn: parent
                        text: "⌫"
                        color: "#edf2f5"
                    }
                }
            }
        }
    }
}
