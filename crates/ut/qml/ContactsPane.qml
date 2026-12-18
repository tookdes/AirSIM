import QtQuick 2.4
import Ubuntu.Components 1.3
import "api.js" as Api
import "Translation.js" as T
import "ContactLookup.js" as Lookup

Item {
    id: pane
    objectName: "contactsInner"
    property var appRoot

    readonly property var allContacts: pane.appRoot && pane.appRoot.contacts
            ? pane.appRoot.contacts : []
    property string search: ""
    readonly property var filtered: {
        var list = pane.allContacts
        var term = pane.search
        if (!term) return list
        var out = []
        for (var i = 0; i < list.length; i++) {
            if (Lookup.matchesSearch(list[i], term)) out.push(list[i])
        }
        return out
    }

    Field {
        id: searchField
        objectName: "contactsSearchField"
        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.margins: units.gu(1)
        placeholderText: T.tr(pane.appRoot, "搜索姓名或号码")
        text: pane.search
        onTextChanged: pane.search = text
    }

    Label {
        objectName: "emptyContactsLabel"
        anchors.centerIn: parent
        visible: pane.filtered.length === 0
        color: "#8ba0ae"
        wrapMode: Text.Wrap
        width: parent.width - units.gu(6)
        horizontalAlignment: Text.AlignHCenter
        text: pane.appRoot && pane.appRoot.contactsError
              ? T.tr(pane.appRoot, "无法读取系统通讯录")
              : T.tr(pane.appRoot, "通讯录为空")
    }

    ListView {
        objectName: "contactsList"
        anchors.top: searchField.bottom
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.topMargin: units.gu(0.5)
        clip: true
        visible: pane.filtered.length > 0
        model: pane.filtered
        delegate: ListItem {
            height: units.gu(8)
            color: "transparent"
            onClicked: pane.appRoot.showContact(modelData)
            Column {
                anchors.verticalCenter: parent.verticalCenter
                anchors.left: parent.left
                anchors.leftMargin: units.gu(2)
                anchors.right: parent.right
                anchors.rightMargin: units.gu(2)
                Label {
                    color: "#edf2f5"
                    text: modelData.name || ""
                    elide: Text.ElideRight
                    width: parent.width
                }
                Label {
                    color: "#8ba0ae"
                    font.pixelSize: FontUtils.sizeToPixels("small")
                    text: (modelData.phones && modelData.phones.length)
                          ? modelData.phones[0] : ""
                }
            }
        }
    }
}
