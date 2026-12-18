import QtQuick 2.4
import QtContacts 5.0
import "ContactLookup.js" as Lookup

Item {
    id: galera
    objectName: "contactsGalera"
    property var appRoot

    function rebuild() {
        if (!galera.appRoot) return
        var out = []
        var contacts = contactModel.contacts || []
        for (var i = 0; i < contacts.length; i++) {
            var snap = Lookup.snapshot(contacts[i])
            if (snap.name && snap.phones && snap.phones.length)
                out.push(snap)
        }
        galera.appRoot.contacts = out
    }

    ContactModel {
        id: contactModel
        objectName: "galeraContactModel"
        manager: "galera"
        autoUpdate: true
        onContactsChanged: galera.rebuild()
        onErrorChanged: {
            if (error) {
                console.log("[contacts] " + error)
                if (galera.appRoot)
                    galera.appRoot.contactsError = String(error)
            } else if (galera.appRoot) {
                galera.appRoot.contactsError = ""
            }
            galera.rebuild()
        }
    }

    Component.onCompleted: galera.rebuild()
}
