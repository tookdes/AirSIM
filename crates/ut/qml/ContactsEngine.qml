import QtQuick 2.4

Item {
    id: engine
    objectName: "contactsEngine"
    property var appRoot
    readonly property bool headless: Qt.platform.pluginName === "offscreen"
                                     || Qt.platform.pluginName === "minimal"

    function seedMock() {
        if (!engine.appRoot) return
        engine.appRoot.contacts = [
            { id: "mock-wang", name: "小王", phones: ["13800138000"] },
            { id: "mock-10086", name: "中国移动", phones: ["10086"] }
        ]
        engine.appRoot.contactsError = ""
    }

    function maybeSeed() {
        if (!engine.appRoot || !engine.appRoot.booted) return
        if (engine.headless || engine.appRoot.mock)
            engine.seedMock()
    }

    Loader {
        id: galeraLoader
        objectName: "galeraLoader"
        active: engine.appRoot && engine.appRoot.booted
                && !engine.appRoot.mock && !engine.headless
        source: "ContactsGalera.qml"
        onLoaded: {
            if (item) item.appRoot = engine.appRoot
        }
    }

    Component.onCompleted: engine.maybeSeed()
}
