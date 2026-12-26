import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Page {
    id: page
    objectName: "composePage"
    property var appRoot

    header: PageHeader {
        id: header
        title: T.tr(page.appRoot, "撰写短信")
    }

    Rectangle { anchors.fill: parent; color: "#0d1318" }

    Column {
        anchors.top: parent.top
        anchors.topMargin: header.height + units.gu(2)
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.margins: units.gu(2)
        spacing: units.gu(1.5)

        Label { text: T.tr(page.appRoot, "号码"); color: "#8ba0ae" }
        Field {
            id: numberField
            objectName: "composeNumberField"
            width: parent.width
            placeholderText: T.tr(page.appRoot, "号码")
            text: page.appRoot ? page.appRoot.composeNumber : ""
            inputMethodHints: Qt.ImhDialableCharactersOnly
        }
        Label { text: T.tr(page.appRoot, "短信内容"); color: "#8ba0ae" }
        Field {
            id: bodyField
            objectName: "composeBodyField"
            width: parent.width
            height: units.gu(12)
            placeholderText: T.tr(page.appRoot, "短信内容")
            text: page.appRoot ? page.appRoot.composeBody : ""
        }
        AbstractButton {
            objectName: "composeSendButton"
            width: parent.width
            height: units.gu(5)
            onClicked: {
                var number = numberField.text
                var body = bodyField.text
                page.appRoot.send(number, body, function () {
                    if (page && page.appRoot && page.appRoot.isCurrent(page)
                            && numberField.text === number && bodyField.text === body)
                        page.appRoot.showTab("messages")
                })
            }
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
