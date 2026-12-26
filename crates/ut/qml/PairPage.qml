import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Page {
    id: page
    objectName: "pairPage"
    property var appRoot

    header: PageHeader {
        id: header
        title: T.tr(page.appRoot, "配对安卓")
    }

    Rectangle { anchors.fill: parent; color: "#0d1318" }

    Column {
        anchors.top: parent.top
        anchors.topMargin: header.height + units.gu(2)
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.margins: units.gu(2)
        spacing: units.gu(1.5)

        Label {
            width: parent.width
            wrapMode: Text.Wrap
            color: "#8ba0ae"
            text: T.tr(page.appRoot, "在安卓打开两分钟配对窗口，填写 IPv4 与端口，再输入六位码。")
        }
        Label { text: T.tr(page.appRoot, "安卓地址"); color: "#8ba0ae" }
        Field {
            id: hostField
            objectName: "pairHostField"
            width: parent.width
            placeholderText: "192.168.1.8"
            text: page.appRoot && page.appRoot.host ? page.appRoot.host : ""
        }
        Label { text: T.tr(page.appRoot, "配对端口"); color: "#8ba0ae" }
        Field {
            id: portField
            objectName: "pairPortField"
            width: parent.width
            placeholderText: "18070"
            inputMethodHints: Qt.ImhDigitsOnly
        }
        Label { text: T.tr(page.appRoot, "六位配对码"); color: "#8ba0ae" }
        Field {
            id: codeField
            objectName: "pairCodeField"
            width: parent.width
            placeholderText: "123456"
            echoPassword: true
            inputMethodHints: Qt.ImhDigitsOnly
        }
        AbstractButton {
            objectName: "pairStartButton"
            width: parent.width
            height: units.gu(5)
            onClicked: {
                var app = page.appRoot
                var port = /^[0-9]+$/.test(portField.text) ? Number(portField.text) : 0
                Api.post("/pair", {
                    host: hostField.text,
                    port: isNaN(port) ? 0 : port,
                    code: codeField.text
                }, function (status, data) {
                    app.done(status, data)
                    if (status === 200 && page && app.isCurrent(page)) app.showTab("dial")
                })
            }
            Rectangle {
                anchors.fill: parent
                radius: units.gu(1)
                color: "#22b8cf"
                Label {
                    anchors.centerIn: parent
                    text: T.tr(page.appRoot, "开始配对")
                    color: "#0d1318"
                }
            }
        }
        Label {
            objectName: "pairError"
            width: parent.width
            wrapMode: Text.Wrap
            color: "#e24b4a"
            text: page.appRoot ? page.appRoot.errorMessage : ""
        }
    }
}
