import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T

Page {
    id: page
    objectName: "contactDetailPage"
    property var appRoot
    readonly property var contact: page.appRoot ? page.appRoot.selectedContact : null

    header: PageHeader {
        id: header
        title: page.contact && page.contact.name
               ? page.contact.name
               : T.tr(page.appRoot, "通讯录")
    }

    Rectangle { anchors.fill: parent; color: "#0d1318" }

    Column {
        anchors.top: parent.top
        anchors.topMargin: header.height + units.gu(2)
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.margins: units.gu(2)
        spacing: units.gu(1.5)

        Repeater {
            model: page.contact && page.contact.phones ? page.contact.phones : []
            Column {
                width: parent.width
                spacing: units.gu(0.8)
                Label {
                    objectName: "contactPhoneLabel"
                    color: "#edf2f5"
                    font.pixelSize: FontUtils.sizeToPixels("large")
                    text: modelData
                }
                Row {
                    spacing: units.gu(1)
                    AbstractButton {
                        objectName: "contactCallButton"
                        width: units.gu(12)
                        height: units.gu(4.5)
                        onClicked: {
                            Api.post("/dial-number", { number: modelData }, function () {
                                page.appRoot.refreshState(function () {
                                    Api.post("/dial", {}, function () {
                                        page.appRoot.showTab("dial")
                                        page.appRoot.refreshState()
                                    })
                                })
                            })
                        }
                        Rectangle {
                            anchors.fill: parent
                            radius: units.gu(1)
                            color: "#3ddc84"
                            Label {
                                anchors.centerIn: parent
                                text: T.tr(page.appRoot, "拨号")
                                color: "#0d1318"
                            }
                        }
                    }
                    AbstractButton {
                        objectName: "contactSmsButton"
                        width: units.gu(12)
                        height: units.gu(4.5)
                        onClicked: page.appRoot.showCompose(modelData)
                        Rectangle {
                            anchors.fill: parent
                            radius: units.gu(1)
                            color: "#233340"
                            Label {
                                anchors.centerIn: parent
                                text: T.tr(page.appRoot, "短信")
                                color: "#edf2f5"
                            }
                        }
                    }
                }
            }
        }
    }
}
